class GotyController < ApplicationController
  before_action   :is_admin?, except: [:index, :show]

  before_action   :set_goty_links, only: [:show, :edit]

  def index
    @years = Goty.sorted
    unless logged_in?
      @years = @years.published.nonempty
      if @years.size == 1
        return redirect_to goty_path(year: @years.first.year)
      elsif @years.empty?
        render '404', status: 404
        return
      end
    end
    @page_title = "top games by year"
  end

  def show
    @goty = Goty.find_by_year(params[:year])
    if @goty.blank? || @goty.goty_games.empty? || (!logged_in?  && !@goty.published?)
      render '404', status: 404
      return
    end
    @page_title = "tekniklr's top #{ActionController::Base.helpers.pluralize @goty.top_num, 'game'} of #{@goty.year}"
    page_title @page_title
  end

  def edit
    year = params[:year] || Date.today.year
    page_title "Editing #{year} GOTY"
    @goty = Goty.find_or_create_by(year: year)
    unless @goty.errors.empty?
      render '404', status: 404
      return
    end

    # remove any games that were changed to not have the current release year
    @goty.goty_games.each do |goty|
      logger.debug "************ verifying releae year of #{goty.game.name}: #{goty.game.release_year} == #{year}?"
      (goty.game.release_year.to_s == year.to_s) or goty.destroy
    end

    # add any new games played with the current release year
    RecentGame.visible.goty_eligible(year).each do |game|
      (@goty.goty_games.where(game_id: game.id).size == 0) or next
      logger.debug "************ adding missing game to #{year}: #{game.name}"
      @goty.goty_games.create(game_id: game.id, sort: @goty.goty_games.size+1)
    end

    # update the goty game last_played dates to be the recent game last_played
    # date only if the latter is still in the goty year
    @goty.goty_games.each do |gg|
      if gg.game.last_played.blank? || (gg.game.last_played <= Date.new(@goty.year, 12, 31))
        logger.debug "************ updating last played for #{gg.game.name}"
        gg.update_attribute(:last_played, gg.game.last_played)
      end
    end
  end

  def sort
    goty = Goty.find_by_year(params[:year])
    id_order = params[:game_ids]
    sort = 0 # set this here so it can be used by both the sorted and hidden games
    logger.debug "************ resorting games as #{id_order.inspect}..."
    id_order.each do |id|
      gg = goty.goty_games.find id
      sort += 1
      logger.debug "************ id #{id} to order #{sort}..."
      gg.update_attribute(:sort, sort)
    end
    # in case a RecentGame has been hidden and thus isn't passed with id_order,
    # change its sort, too, so it doesn't potentioally take up one of the top
    # 10 spots
    sort += 1000 # shove them safely at the bottom of the list, but they don't
                # have to be sorted amongst each other so they can all get the
                # same big fake number
    logger.debug "************ moving hidden games to the bottom of the list..."
    goty.goty_games.where('id not in (?)', id_order).each do |gg|
      gg.update_attribute(:sort, sort)
    end
    head :ok
  end

  def update_explanation
    goty = Goty.find(params[:goty_id])
    respond_to do |format|
      if goty.update_attribute(:explanation, params[:goty][:explanation])
        format.html { redirect_to(goty, notice: 'Explanation updated.') }
        format.json { respond_with_bip(goty) }
      else
        format.html { redirect_to(goty, error: 'Unable to update explanation!') }
        format.json { respond_with_bip(goty) }
      end
    end
  end

  def update_game_explanation
    goty_game = GotyGame.find(params[:goty_game_id])
    respond_to do |format|
      if goty_game.update_attribute(:explanation, params[:goty_game][:explanation])
        format.html { redirect_to(goty_game.goty, notice: 'Explanation updated.') }
        format.json { respond_with_bip(goty_game) }
      else
        format.html { redirect_to(goty_game.goty, error: 'Unable to update explanation!') }
        format.json { respond_with_bip(goty_game) }
      end
    end
  end

  def update_published
    goty = Goty.find(params[:goty_id])
    if goty.update_attribute(:published, !goty.published?)
      head :ok
    else
      render json: goty.errors.full_messages, status: :unprocessable_entity
    end
  end

  private

  def set_goty_links
    @gotys = []
    Goty.find_or_create_by(year: Date.today.year)
    Goty.sorted.each do |goty|
      (!goty.published? && !logged_in?) and next
      @gotys << goty
    end
  end

end