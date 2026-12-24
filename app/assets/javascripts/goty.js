//= require Sortable
//= require jquery-sortable

$.ajaxSetup({
  headers: {
    'X-CSRF-Token': $('meta[name="csrf-token"]').attr('content')
  }
});

$(document).ready(function() {
  $('.spoiler_reveal').on('click', function() {
    var spoiler_content_id = $(this).attr("data-id");
    var content_div = $('#'+spoiler_content_id);
    $(this).hide();
    content_div.fadeIn('normal');
  });
});