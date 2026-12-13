require 'test_helper'

class ApplicationHelperTest < ActionView::TestCase
  test 'inline_svg embeds a scoped svg' do
    svg = inline_svg('ecosystems-logo.svg')

    assert_includes svg, '<svg aria-hidden="true" focusable="false"'
    refute_includes svg, '<?xml'
    refute_match(/url\(#clippath\)/, svg)
    refute_match(/url\(#clippath-1\)/, svg)
    refute_includes svg, 'class="cls-1"'
  end

  test 'inline_svg scopes repeated instances independently' do
    header_svg = inline_svg('ecosystems-logo.svg')
    footer_svg = inline_svg('ecosystems-logo-white.svg')

    header_ids = header_svg.scan(/\bid="([^"]+)"/).flatten
    footer_ids = footer_svg.scan(/\bid="([^"]+)"/).flatten
    assert_empty header_ids & footer_ids
  end

  test 'inline_svg rejects path traversal' do
    assert_raises(ArgumentError) { inline_svg('../secret.svg') }
  end
end
