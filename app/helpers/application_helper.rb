module ApplicationHelper
  def meta_title
    @meta_title ||= "#{app_name} | #{app_description}"
  end

  def meta_description
    @meta_description ||= app_description
  end

  def app_name
    "ecosyste.ms"
  end

  def app_description
    'Tools and datasets to support, sustain, and secure critical digital infrastructure.'
  end

  def bootstrap_icon(symbol, options = {})
    return "" if symbol.nil?
    icon = BootstrapIcons::BootstrapIcon.new(symbol, options)
    content_tag(:svg, icon.path.html_safe, icon.options)
  end

  def inline_svg(filename)
    raise ArgumentError, 'invalid SVG filename' unless filename.match?(/\A[A-Za-z0-9_.-]+\z/)

    svg = Rails.root.join('app/assets/images', filename).read
    svg = svg.sub(/\A<\?xml[^?]*\?>\s*/, '')
    @inline_svg_count = (@inline_svg_count || 0) + 1
    suffix = "svg#{@inline_svg_count}"

    svg.scan(/\bid="([^"]+)"/).flatten.uniq.each do |id|
      svg.gsub!(%Q{id="#{id}"}, %Q{id="#{id}-#{suffix}"})
      svg.gsub!("url(##{id})", "url(##{id}-#{suffix})")
      svg.gsub!(%Q{href="##{id}"}, %Q{href="##{id}-#{suffix}"})
    end

    class_names = svg.scan(/\bclass="([^"]+)"/).flatten.flat_map(&:split).uniq
    class_names.each do |class_name|
      svg.gsub!(/(?<![\w-])#{Regexp.escape(class_name)}(?![\w-])/, "#{class_name}-#{suffix}")
    end

    svg.sub!(/<svg\b/, '<svg aria-hidden="true" focusable="false"')
    svg.html_safe
  end
end
