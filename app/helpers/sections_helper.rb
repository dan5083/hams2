# app/helpers/sections_helper.rb
module SectionsHelper
  # ── Contract review trust classes ────────────────────────────────────
  #
  # How far the booking in front of the reviewer can be trusted, from two
  # facts about the PART:
  #   repeat  - we have released this part before (another live works order
  #             on it has parts released), so the route has been run and
  #             shipped. A WO in the review queue has never been released
  #             itself, so it cannot vouch for its own part.
  #   drawing - the part has at least one file on it.
  # Listed riskiest first; the queue is shown in this order.
  CONTRACT_REVIEW_TRUST = {
    new_no_drawing: {
      label: "New part · no drawing", heading: "New parts — no drawing",
      pill: "bg-red-100 text-red-800", bar: "bg-red-50 text-red-900", border: "border-red-400",
      hint: "Never released and nothing on file to check the route against. Check process, thickness, masking and price against the PO line by line."
    },
    new_drawing: {
      label: "New part · drawing", heading: "New parts — drawing on file",
      pill: "bg-orange-100 text-orange-800", bar: "bg-orange-50 text-orange-900", border: "border-orange-400",
      hint: "Never released. Check the route and thickness against the drawing."
    },
    repeat_no_drawing: {
      label: "Repeat · no drawing", heading: "Repeats — no drawing",
      pill: "bg-yellow-100 text-yellow-800", bar: "bg-yellow-50 text-yellow-900", border: "border-yellow-400",
      hint: "Released before, but there is no drawing on the part. Check issue, quantity and price against the PO."
    },
    repeat: {
      label: "Repeat", heading: "Repeats",
      pill: "bg-green-100 text-green-800", bar: "bg-green-50 text-green-900", border: "border-green-400",
      hint: "Released before, drawing on file. Check issue, quantity and price against the PO."
    }
  }.freeze

  # The contract review queue split into trust classes, riskiest first:
  #   [[:new_no_drawing, [job, ...]], [:repeat, [job, ...]]]   (empty classes omitted)
  # One query for the whole queue to find the parts released before. A
  # process group is one row (its lead) and takes the class of its least
  # trusted member.
  def contract_review_trust_groups(rows)
    members  = rows.to_h { |job| [job.wo.id, contract_review_members(job.wo)] }
    part_ids = members.values.flatten.map(&:part_id).compact.uniq
    released = WorksOrder.active.where(part_id: part_ids).where("quantity_released > 0")
                         .distinct.pluck(:part_id).to_set
    order    = CONTRACT_REVIEW_TRUST.keys

    grouped = rows.group_by do |job|
      members[job.wo.id].map { |wo| contract_review_trust_key(wo.part, released) }.min_by { |k| order.index(k) }
    end
    order.filter_map { |key| [key, grouped[key]] if grouped[key].present? }
  end

  # The same class for ONE works order, for its own page - so a job opened
  # from the queue is still red/orange once the queue is out of sight. nil
  # once it is out of the queue (review signed, released or voided). Read
  # through the record owner, so a group member shows its bar's class, as
  # the queue does.
  def works_order_review_trust(wo)
    return if wo.voided? || wo.contract_review_signed? || wo.release_notes.exists?
    members  = contract_review_members(wo.process_record_owner || wo)
    released = WorksOrder.active.where(part_id: members.map(&:part_id).compact.uniq)
                         .where("quantity_released > 0").distinct.pluck(:part_id).to_set
    members.map { |m| contract_review_trust_key(m.part, released) }
           .min_by { |k| CONTRACT_REVIEW_TRUST.keys.index(k) }
  end

  def contract_review_trust_key(part, released_part_ids)
    repeat  = part.present? && released_part_ids.include?(part.id)
    drawing = part.present? && part.has_files?
    if repeat
      drawing ? :repeat : :repeat_no_drawing
    else
      drawing ? :new_drawing : :new_no_drawing
    end
  end

  def contract_review_members(wo)
    wo.process_lead? ? wo.process_group.members.where(voided: false).to_a : [wo]
  end

  # Under the class pill: whether the part's route has been checked against
  # a drawing/specification (Part#route_checked - see PartRouteCheck), and
  # anything waiting on it. link: false inside a card that is itself a link.
  def route_check_note(part, link: true)
    return if part.nil?
    bits = []
    if (stamp = part.route_checked)
      on = (Time.zone.parse(stamp["at"].to_s).strftime("%d %b") rescue nil)
      bits << content_tag(:span, "✓ #{stamp['regenerated'] ? 'regenerated' : 'route checked'} #{on}".strip,
                          class: "text-green-700", title: "Against: #{stamp['against']} · by #{stamp['by']}")
    elsif part.ai_clone?
      bits << content_tag(:span, "assistant-created, route not checked", class: "text-red-700")
    end
    case part.route_check_status
    when "proposed" then bits << content_tag(:span, "check result waiting", class: "font-semibold text-blue-700")
    when "pending"  then bits << content_tag(:span, "checking…", class: "text-blue-700") if part.route_check_running?
    when "failed"   then bits << content_tag(:span, "check failed", class: "text-red-700")
    end
    if link && (part.route_check_status == "proposed" || !part.route_checked?)
      label = part.route_check_status == "proposed" ? "open" : (part.has_files? ? "check route" : "add drawing")
      bits << link_to(label, part_path(part, anchor: "route-check"), class: "text-blue-600 underline")
    end
    return if bits.empty?
    content_tag :div, safe_join(bits, " · "), class: "mt-1 text-xs"
  end

  def trust_pill(key)
    t = CONTRACT_REVIEW_TRUST.fetch(key)
    content_tag :span, t[:label], title: t[:hint],
      class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-bold whitespace-nowrap #{t[:pill]}"
  end

  # Thumbnail of the part's designated file (Part#thumbnail_file_index - the
  # last previewable upload; page 1 for PDFs), linking to the full preview
  # in a new tab. Nothing when the part has no previewable file, so the
  # cell just collapses to the text.
  def part_thumb(part, width: 44)
    return if part.nil?
    idx = part.thumbnail_file_index
    return if idx.nil?
    thumb = part.file_thumbnail_url(idx, width: width)
    return if thumb.blank?
    link_to part.file_preview_url(idx), target: "_blank", rel: "noopener",
            class: "shrink-0 block rounded border border-gray-200 overflow-hidden bg-white hover:ring-2 hover:ring-blue-400",
            title: "#{part.file_display_name(idx)} — open drawing" do
      image_tag thumb, alt: "", loading: "lazy", width: width, height: (width * 1.35).round, class: "block"
    end
  end

  # "🖌️ Lacquer" for jobs carrying stopping-off lacquer. Deliberately
  # neutral: the job still sorts ahead of unpromised work, but the only
  # colour on a board row is the promise colour.
  def lacquer_pill(job)
    return unless job.lacquered?
    content_tag :span, "🖌️ Lacquer",
      class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-bold whitespace-nowrap bg-gray-100 text-gray-700",
      title: "Stopping-off lacquer on this job: goes ahead of unpromised work on every board"
  end

  # Every pill a board row carries under the WO number: promise first (it
  # sorts first), then lacquer. Nothing when the job has neither.
  def job_pills(job)
    pills = [promise_pill(job.promise), lacquer_pill(job)].compact
    return if pills.empty?
    content_tag :div, safe_join(pills, " "), class: "mt-1 flex flex-wrap gap-1"
  end

  # Row tint is the promise colour only.
  def board_row_class(job)
    promise_row_class(job.promise)
  end

  # One-line text cell with the full text on hover. Long op text (seal,
  # next op, masking instruction, spec) was wrapping into five-line rows
  # once the boards went full width.
  def clipped_cell(text, max: 90, extra: "")
    text = text.to_s.gsub(/\*+/, "").gsub(/\s+/, " ").strip
    return content_tag(:span, "—", class: "text-gray-400") if text.blank?
    content_tag :span, text.truncate(max), class: "block max-w-xs truncate #{extra}", title: text
  end

  # Dye pill coloured for the dye. Matched on the label text ("Black dye
  # for 25-30 minutes"); anything unrecognised falls back to purple.
  DYE_PILL_CLASSES = [
    [/\bblack\b/i, "bg-gray-900 text-white"],
    [/\bred\b/i,   "bg-red-600 text-white"],
    [/\bgreen\b/i, "bg-green-600 text-white"],
    [/\bgold\b/i,  "bg-yellow-400 text-yellow-950"],
    [/\bblue\b/i,  "bg-blue-600 text-white"],
  ].freeze

  def dye_pill(label)
    return content_tag(:span, "—", class: "text-gray-400") if label.blank?
    klass = DYE_PILL_CLASSES.find { |re, _| label.match?(re) }&.last || "bg-purple-100 text-purple-800"
    content_tag :span, label, class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-bold whitespace-nowrap #{klass}"
  end
end
