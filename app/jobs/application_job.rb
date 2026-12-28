class ApplicationJob < ActiveJob::Base

  protected

  # allowlist platforms and hosts which serve images for those platforms
  ALLOWED_PLATFORMS_HOSTS = {
    'psn' => [
      'image.api.playstation.com'
    ],
    'xbox' => [
      'store-images.s-microsoft.com',
      'images-eds.xboxlive.com'
    ],
    'steam' => [
      'shared.cloudflare.steamstatic.com'
    ],
    'switch' => [
      'atum-img-lp1.cdn.nintendo.net'
    ],
    'hardcover' => [
      'assets.hardcover.app'
    ],
    'lastfm' => [
      'lastfm-img.freetls.fastly.net'
    ],
    'letterboxd_thumb' => [
      'a.ltrbxd.com'
    ],
    'letterboxd_big' => [
      'a.ltrbxd.com'
    ],
  }.freeze

  # sometimes querying a service has a temporary error - in this case we
  # should defer the next retry until a later time than normal
  def defer_retry(job_name, defer_hours, &method)
    raise "No method provided" if method.nil?
    cache_key = 'failed_' + job_name.downcase.gsub(/\s+/, '_').gsub(/[^_A-Za-z0-9]/, '')
    next_check = Rails.cache.read(cache_key)
    if next_check.blank? || (Time.now >= next_check)
      Rails.logger.info "No previous error on #{job_name} task, or past retry limit..."
      begin
        method.call
      rescue => exception
        Rails.logger.warn "Error running #{job_name} task!"
        next_time = Time.now+defer_hours.hours
        Rails.cache.write(cache_key, next_time)
        ErrorMailer.background_error("running #{job_name} task", exception, defer_time: next_time).deliver_now
      end
    else
      Rails.logger.info "#{job_name} task deferred until at least #{next_check.to_fs(:precise)}"
    end
  end

  def get_xml(url)
    xml  = HTTParty.get(url).body
    feed = Feedjira.parse(xml)
    feed.entries
  end

  # removes all non-alphanumeric characters and whitespace, to hopefully be
  # more able to compare matching titles from different sources
  def normalize_title(title)
    title.to_s.downcase.gsub(/[^A-Za-z0-9]/, '')
  end

  # builds a strict, filesystem-safe cache filename component from untrusted
  # input
  def safe_cache_filename(title)
    require 'active_storage'
    spec = Gem::Specification.find_by_name("activestorage")
    require File.join(spec.full_gem_path, "app/models/active_storage/filename.rb").to_s
    normalized = normalize_title(title)
    sanitized = ActiveStorage::Filename.new(normalized).sanitized
    return nil if sanitized.blank?
    return nil unless sanitized.match?(/\A[A-Za-z0-9]+\z/)
    sanitized[0, 120]
  end

  # only allow safe, expected remote URLs
  def safe_remote_url(url, platform = nil)
    require 'uri'
    require 'ipaddr'
    require 'resolv'

    # check that it's a legitimate url
    begin
      uri = URI.parse(url.to_s)
    rescue URI::InvalidURIError
      Rails.logger.warn "URL #{url} invalid!"
      return false
    end

    unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
      Rails.logger.warn "URL #{url} not http/https!"
      return false
    end

    if uri.host.blank?
      Rails.logger.warn "URL #{url} has no host?!"
      return false
    end

    # ensure no username/password is being sent
    unless (uri.user.nil? && uri.password.nil?)
      Rails.logger.warn "URL #{url} is sending credentials"
      return false
    end

    # check that it's an allowed url
    ALLOWED_PLATFORMS_HOSTS.keys.include?(platform) or return false
    allowed_hosts = ALLOWED_PLATFORMS_HOSTS[platform.to_s]
    host = uri.host.downcase
    if allowed_hosts.present?
      unless allowed_hosts.include?(uri.host)
        Rails.logger.warn "Host #{host} not allowlisted for #{platform}!"
        return false
      end
    else
      Rails.logger.warn "No hosts allowlisted for #{platform}! (requested host: #{host})"
      return false
    end

    # check that it's not doing anything hinky
    tests = ['loopback', 'private', 'link_local', 'multicast', 'unspecified']
    Resolv.each_address(uri.host) do |ip_string|
      ip = IPAddr.new(ip_string)
      tests.each do |test|
        test_method = test+'?'
        if ip.respond_to?(test_method)
          if ip.send(test_method)
            Rails.logger.warn "URL #{url} is #{test}!"
            return false
          end
        else
          Rails.logger.info "Current ruby version doesn't have IPAddr##{test_method}"
        end
      end
    end

    # no flags raised
    return uri.to_s
  end

  # verify that a url is both safe and working
  def http_status_good(url, platform = nil)
    HTTParty.get(url).response.code == '200'
  end

  # used when a job references a remote image which should be served locally
  def store_local_copy(url, platform, title)
    Rails.logger.info "Storing locally cached file: #{title} for #{platform} from #{url}..."

    cache_path = 'remote_cache'
    cache_dir = File.join(Rails.public_path, cache_path)
    unless File.exist?(cache_dir)
      Dir.mkdir(cache_dir)
    end

    ALLOWED_PLATFORMS_HOSTS.keys.include?(platform) or return false

    safe_filename = safe_cache_filename(title)
    safe_filename or return false

    safe_url = safe_remote_url(url, platform)
    safe_url or return false

    filename = platform+'_'+safe_filename
    file_path = File.join(cache_dir, filename)
    web_path = Rails.application.routes.url_helpers.root_path+cache_path+'/'+filename

    expanded_cache_dir = File.expand_path(cache_dir) + File::SEPARATOR
    expanded_file_path = File.expand_path(file_path)
    expanded_file_path.start_with?(expanded_cache_dir) or return false

    # if there is already a file with the specified filename then just return
    # that path
    File.exist?(file_path) and return web_path

    # if we can't actually get the remote copy then don't do anything
    http_status_good(safe_url, platform) or return false

    # if we got to this point, download the remote asset and store it
    File.open(file_path, "w") do |file|
      file.binmode
      HTTParty.get(safe_url, stream_body: true) do |fragment|
        file.write(fragment)
      end
    end

    return web_path
  end

  # will remove all locally cached remote files for a platform, unless they
  # match any filenams provided in keep_filenames
  def clear_local_copies(platform, keep_filenames = [])
    ALLOWED_PLATFORMS_HOSTS.keys.include?(platform) or return false
    exclude_files = keep_filenames.collect do |filename|
      platform+'_'+normalize_title(filename)
    end
    remote_cache_dir = Rails.root.join(Rails.public_path, 'remote_cache')
    remote_cache_dir.children.each do |file|
      file.file? or next
      (file.basename.to_s =~ /\A#{platform}_/) or next
      exclude_files.include?(file.basename.to_s) and next
      Rails.logger.info "Deleting cached file: #{file.basename}"
      File.delete(file)
    end
  end

  # Makes a request to an API - originally from talking to Bluesky API, but
  # easily more general purpose
  MAX_TRIES = 5
  def make_request(url, body: {}, params: {}, headers: {}, type: 'POST', auth_token: false, auth_type: 'Bearer', user_agent: 'Mozilla/5.0 (Macintosh; Darwin 24.3.0 Darwin Kernel Version 24.3.0: Thu Jan  2 20:24:16 PST 2025; root:xnu-11215.81.4~3/RELEASE_ARM64_T6000; en-US) Gecko/20100401 Firefox/4.0', content_type: "application/json", url_encoded: false, tries: 1)
    Rails.logger.info "Attempt #{tries}/#{MAX_TRIES}: #{type} request to #{url}..."

    uri = URI.parse(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == "https")
    http.open_timeout = 10
    http.read_timeout = 60
    http.write_timeout = 60

    params.present? and uri.query = URI.encode_www_form(params)

    headers["Content-Type"] = content_type
    if url_encoded
      headers["Content-Type"] = 'application/x-www-form-urlencoded'
    end

    if auth_token
      headers["Authorization"] = "#{auth_type} #{auth_token}"
    end
    headers['user-agent'] = user_agent

    request = (type == 'POST') ? Net::HTTP::Post.new(uri.request_uri, headers) : Net::HTTP::Get.new(uri.request_uri, headers)

    if body.present?
      request.body =  if body.is_a?(Hash)
                        if url_encoded
                          URI.encode_www_form(body)
                        else
                          body.to_json
                        end
                      else
                        body
                      end
    end

    begin
      response = http.request(request)
    rescue Net::ReadTimeout => exception
      if tries < MAX_TRIES
        response = make_request(url, body: body, params: params, headers: headers, type: type, auth_token: auth_token, auth_type: auth_type, user_agent: user_agent, content_type: content_type, url_encoded: url_encoded, tries: tries+1)
      else
        raise exception
      end
    end

    # to get the Net::HTTPResponse subclass for a specific HTTP code, use
    #    Net::HTTPResponse::CODE_TO_OBJ['XXX']
    # some cloudflare codes are not supported (521, etc)
    case response
    when Net::HTTPSuccess then
      # all good
    when Net::HTTPRedirection then
      # for a redirect, don't process automatically here (while it would be
      # easy enough to call make_request() again with this location, it's
      # possible there are additional metadata in the location params to do
      # something else with [this is true for the PlayStation API])
      return response['location']
    when Net::HTTPUnauthorized, Net::HTTPTooManyRequests, Net::HTTPForbidden, Net::HTTPNotFound then
      raise net_http_error(response, tries: tries)
    when Net::HTTPBadRequest then
      begin
        if JSON.parse(response.body).has_key?('playerstats')
          # the steam API really overreacts when a game has no achievements and
          # you try to query those achievements
          return JSON.parse(response.body)
        end
      rescue JSON::ParserError
        # this fine - just do the normal behavior outside the return block
      end
      raise net_http_error(response, tries: tries)
    else
      if tries < MAX_TRIES
        # otherwise, retry in case this is a transient error
        response = make_request(url, body: body, params: params, headers: headers, type: type, auth_token: auth_token, auth_type: auth_type, user_agent: user_agent, content_type: content_type, url_encoded: url_encoded, tries: tries+1)
      else
        # other otherwise, give up
        raise net_http_error(response, tries: tries)
      end
    end

    if response.respond_to?('content_type') && response.respond_to?('body')
      response.content_type == "application/json" ? JSON.parse(response.body) : response.body
    elsif tries < MAX_TRIES
      # retry in case this is a transient error
      make_request(url, body: body, params: params, headers: headers, type: type, auth_token: auth_token, auth_type: auth_type, user_agent: user_agent, content_type: content_type, url_encoded: url_encoded, tries: tries+1)
    else
      raise net_http_error(response, tries: tries, additional_message: "got a malformed response lacking a content_type or a body")
    end
  end

  private

  def net_http_error(response, tries: false, additional_message: false)
    message = "#{response.respond_to?('code') ? response.code : 'Unanticipated'} response"
    tries and message += " after #{tries} attempts"
    additional_message and message += "; #{additional_message}"
    message += " - \n\n"
    if response.respond_to?('content_type') && response.respond_to?('body')
      message += (response.content_type == "application/json") ? JSON.parse(response.body).inspect : response.body.inspect
    else
      message += response.inspect
    end
    if response.respond_to?(:each_header)
      message += "\n\nHeaders:\n"
      response.each_header.to_h.each do |key, value|
        message += "\t#{key}: #{value}\n"
      end
    end
    message += "\n\n"
    message
  end

end