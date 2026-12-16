# app/services/quote_service.rb
#
# The assistant's entry point for quoting. Two calls, deliberately:
#
#   1. create_from_request — in the SAME run the drawings were uploaded in
#      (base64 is stripped from the request when the run ends). Finds or
#      creates the part for each line, attaches the run's drawings to every
#      part it creates, and raises the quote. Nothing is emailed.
#   2. send! — after the user has seen the quote and said "send it". Emails
#      the enquirer with the quote PDF and the parts' drawings (fetched from
#      Cloudinary, so it works on any later turn).
#
# Parts are created FULLY CONFIGURED: the caller supplies the same
# customisation_data["operation_selection"] the part form would (treatments
# with operation_id + selected_jig_type, alloy, aerospace flag...), plus a
# jigging location, because the shop wants jigging decided at quote time.
# A part that fails Part's own validation fails the whole call — no half-
# built parts and no quote against a part that doesn't exist.
#
# Usage from AI assistant:
#   QuoteService.create_from_request(
#     customer_name:  "Exact Customer Name",
#     title:          "PD67711-00 — Door Upper Hinge Insert",
#     summary:        "Hard Anodising 50µm, Hot Water Seal, DEF-STAN 03-25",
#     enquirer_email: "buyer@customer.com",
#     enquirer_name:  "Jane Buyer",
#     items: [                       # per-piece lines; the MOC shortfall is a
#                                    # part-less line: { description: "Minimum
#                                    # order charge", quantity: 1, unit_amount: 205.00 }
#       { part_number: "PD67711-00", part_issue: "A", quantity: 10, unit_amount: 4.50,
#         description: "Hard Anodising 50µm — PD67711-00, Door Upper Hinge Insert",
#         part: {                      # omit when the part already exists in HAMS
#           description: "Door Upper Hinge Insert",
#           specification: "DEF-STAN 03-25 Type III 50µm",
#           material: "6082-T6", specified_thicknesses: "50 µm",
#           process_type: "anodising", aerospace_defense: false,
#           jigging_location: "Hang from Ø6.5 hole, contact inside bore only",
#           operation_selection: { "treatments" => [ { ...as the part form posts... } ] }
#         },
#         attachment_indexes: [0]      # which of the run's files are this part's drawing(s); omit = all
#       }
#     ],
#     request_id: @request_id
#   )
class QuoteService
  class Error < StandardError; end

  # An uploaded-file stand-in for base64 blocks out of an assistant run, so
  # Part#upload_file / CloudinaryService see what they'd see from a form.
  RequestFile = Struct.new(:original_filename, :content_type, :tempfile) do
    def path = tempfile.path
  end

  def self.create_from_request(customer_name:, items:, request_id:, title: nil, summary: nil,
                               enquirer_email: nil, enquirer_name: nil, valid_days: Quote::VALIDITY_DAYS, notes: nil)
    customer = find_customer(customer_name) or raise Error, "Customer '#{customer_name}' not found in HAMS. Check the exact name."
    raise Error, "At least one line item is required" if items.blank?

    request = AiAssistantRequest.find(request_id)
    files = request_files(request)
    created_parts = []

    quote = Quote.transaction do
      q = Quote.create!(
        customer: customer, title: title, summary: summary, notes: notes,
        enquirer_email: enquirer_email.presence, enquirer_name: enquirer_name.presence,
        valid_until: Date.current + valid_days.to_i.days,
        ai_request_id: request_id.to_s,
        created_by: request.user # the job runs outside a request; Current.user is unset
      )

      items.each_with_index do |raw, idx|
        item = raw.to_h.transform_keys(&:to_sym)
        part = resolve_part!(customer, item, created_parts)

        if part && created_parts.include?(part)
          wanted = Array(item[:attachment_indexes]).map(&:to_i)
          (wanted.empty? ? files.each_index.to_a : wanted).each do |i|
            f = files[i] or next
            attach!(part, f)
          end
        end
        # unit_amount is the PER-PIECE price and is saved on the part, new or
        # existing. A minimum-order-charge line has no part and no part_number.
        if part && item[:unit_amount].to_f.positive? && part.each_price.to_f != item[:unit_amount].to_f
          part.update!(each_price: item[:unit_amount].to_f)
        end

        q.quote_items.create!(
          part: part, position: idx,
          description: item[:description].presence || "#{part&.display_name} #{part&.description}".strip,
          quantity: item[:quantity].to_i.nonzero? || 1,
          unit_amount: item[:unit_amount].to_f.round(2)
        )
      end
      q
    end

    {
      success: true,
      quote_id: quote.id,
      quote_number: quote.display_name,
      url: "/quotes/#{quote.id}",
      customer: customer.name,
      total_ex_tax: quote.total_ex_tax.to_f.round(2),
      valid_until: quote.valid_until,
      enquirer_email: quote.enquirer_email,
      parts_created: created_parts.map { |p| { id: p.id, part: p.display_name, drawings: p.files.length, url: "/parts/#{p.id}" } },
      parts_reused:  (quote.parts.to_a - created_parts).map { |p| { id: p.id, part: p.display_name, url: "/parts/#{p.id}" } },
      files_in_run:  files.length,
      message: "#{quote.display_name} raised for #{customer.name} — £#{'%.2f' % quote.total_ex_tax} ex-VAT. Not yet sent: call QuoteService.send!(quote_id: \"#{quote.id}\") once the user confirms."
    }
  rescue => e
    Rails.logger.error "[QuoteService] create_from_request: #{e.class}: #{e.message}"
    { success: false, error: e.message }
  ensure
    files&.each { |f| f.tempfile.close! rescue nil }
  end

  # Email the quote. `to` overrides the stored enquirer address (and is saved
  # back); cc goes to the raising user and QUOTES_CC if set.
  def self.send!(quote_id:, to: nil, cc: nil)
    quote = Quote.find(quote_id)
    quote.update!(enquirer_email: to) if to.present?
    raise Error, "#{quote.display_name} has no enquirer email — pass to:" unless quote.can_send?

    mail = QuoteMailer.quote_email(quote, cc: Array(cc).reject(&:blank?))
    mail.deliver_now
    quote.update!(status: "sent", sent_at: Time.current, sent_to: Array(mail.to) + Array(mail.cc))

    {
      success: true, quote_number: quote.display_name, url: "/quotes/#{quote.id}",
      sent_to: quote.sent_to, attachments: mail.attachments.map(&:filename),
      message: "#{quote.display_name} emailed to #{quote.sent_to.join(', ')} with #{mail.attachments.size} attachment(s)."
    }
  rescue => e
    Rails.logger.error "[QuoteService] send!: #{e.class}: #{e.message}"
    { success: false, error: e.message }
  end

  # ---------------------------------------------------------------------------
  # Workbench: turn the REVIEWED form into parts + quote items. `form` is the
  # params hash from quotes/build: parts keyed by proposal key, lines, and
  # header fields. Drawings uploaded to the quote are copied onto every part
  # created here (same Cloudinary asset, referenced from the part's file
  # list — nothing is re-uploaded). All-or-nothing.
  # ---------------------------------------------------------------------------
  def self.finalise!(quote, form)
    form  = form.to_h.deep_stringify_keys
    parts = (form["parts"] || {})
    lines = (form["lines"] || {}).values.sort_by { |l| l["position"].to_i }
    raise Error, "No price lines to save" if lines.empty?

    created = []
    Quote.transaction do
      quote.assign_attributes(
        title: form["title"], summary: form["summary"], notes: form["notes"],
        enquirer_name: form["enquirer_name"].presence, enquirer_email: form["enquirer_email"].presence
      )
      quote.minimum_per_piece = form["minimum_per_piece"] if form.key?("minimum_per_piece") && form["minimum_per_piece"].present?
      quote.save!

      # A part's each price is what the customer was quoted PER PIECE: the
      # sum of that part's lines' unit amounts at the FIRST quantity break
      # (one line per part per break — summing across breaks would double
      # count). The form's each_price overrides it if the reviewer typed
      # one. The MOC line has no part and never touches a part price.
      quoted_each = quoted_each_from_lines(lines)

      # What the assistant proposed for each part's jig — so we can tell a
      # reviewer's change in the Jig type box from the template's default.
      proposed_jigs = quote.proposal_parts.to_h { |p| [p["key"], p["jig_type"]] }

      part_by_key = {}
      parts.each do |key, spec|
        next if spec["skip"] == "1"
        item = {
          part_id:     spec["existing_part_id"].presence,
          part_number: spec["part_number"], part_issue: spec["part_issue"],
          unit_amount: spec["each_price"].presence || quoted_each[key].round(2),
          part: spec.slice("description", "specification", "material", "specified_thicknesses",
                           "special_instructions", "process_type", "aerospace_defense", "jigging_location")
                    .merge("operation_selection" => operation_selection_from(spec, proposed_jig: proposed_jigs[key]))
        }
        item[:part]["aerospace_defense"] = ActiveModel::Type::Boolean.new.cast(spec["aerospace_defense"])
        part = resolve_part!(quote.customer, item, created)
        # Existing parts get the quoted each price too — the quote is the
        # latest word on what this part costs.
        if part && !created.include?(part) && item[:unit_amount].to_d.positive? && part.each_price.to_d != item[:unit_amount].to_d
          part.update!(each_price: item[:unit_amount].to_d)
        end
        part_by_key[key] = part
      end

      # Each created part gets ITS drawings (parts[key][drawing_indexes]);
      # a part with none assigned gets the lot, as before.
      created.each do |p|
        key  = part_by_key.key(p)
        idx  = parts.dig(key, "drawing_indexes")
        idx  = idx.to_s.split(",") if idx.is_a?(String)
        share_drawings!(quote, p, Array(idx).map(&:to_i).select { |i| quote.drawings[i] })
      end

      quote.quote_items.destroy_all
      lines.each_with_index do |l, idx|
        next if l["skip"] == "1"
        components = l["components"]
        components = (JSON.parse(components) rescue []) if components.is_a?(String)
        quote.quote_items.create!(
          part: (l["part_key"].present? ? part_by_key[l["part_key"]] : nil), position: idx,
          description: l["description"], quantity: l["quantity"].to_i.nonzero? || 1,
          unit_amount: l["unit_amount"].to_f.round(2),
          breakdown: Array(components).select { |c| c.is_a?(Hash) }.map { |c| { "description" => c["description"], "unit_amount" => c["unit_amount"].to_f.round(2) } }
        )
      end
      quote.update!(status: "draft")
    end

    { success: true, quote: quote, parts_created: created }
  end

  # ---------------------------------------------------------------------------
  # Workbench preview: the quote the customer would get if the form were
  # saved as it stands, as an UNSAVED Quote with built items and stand-in
  # parts, for quotes/pdf to render. Nothing is written and nothing is
  # validated — a half-filled card still previews.
  # ---------------------------------------------------------------------------
  def self.preview(quote, form, customer:)
    form  = form.to_h.deep_stringify_keys
    lines = (form["lines"] || {}).values.sort_by { |l| l["position"].to_i }

    pv = Quote.new(
      number: quote.number, status: "draft", customer: customer,
      created_at: quote.created_at || Time.current, valid_until: quote.valid_until,
      title: form["title"], summary: form["summary"], notes: form["notes"],
      enquirer_name: form["enquirer_name"].presence, enquirer_email: form["enquirer_email"].presence
    )
    parts = {}
    (form["parts"] || {}).each do |key, spec|
      next if spec["skip"] == "1"
      # An existing part's fields are disabled on the form, so only its id posts.
      parts[key] = (spec["existing_part_id"].present? && Part.find_by(id: spec["existing_part_id"])) ||
                   Part.new(part_number: spec["part_number"], part_issue: spec["part_issue"].presence || "A",
                            description: spec["description"])
    end
    lines.each_with_index do |l, idx|
      next if l["skip"] == "1"
      pv.quote_items.build(part: (l["part_key"].present? ? parts[l["part_key"]] : nil), position: idx,
                           description: l["description"], quantity: l["quantity"].to_i.nonzero? || 1,
                           unit_amount: l["unit_amount"].to_f.round(2))
    end
    pv
  end

  # { part_key => each } from workbench lines: lines at the lowest-position
  # quantity for each part, summed. Skipped lines ignored.
  def self.quoted_each_from_lines(lines)
    live = lines.reject { |l| l["skip"] == "1" || l["part_key"].blank? }
    live.group_by { |l| l["part_key"] }.transform_values do |ls|
      q = ls.min_by { |l| l["position"].to_i }["quantity"].to_i
      ls.select { |l| l["quantity"].to_i == q }.sum { |l| l["unit_amount"].to_d }
    end.tap { |h| h.default = 0.to_d }
  end
  private_class_method :quoted_each_from_lines

  # ---------------------------------------------------------------------------
  # Saved quote: hand edits at any stage (draft, sent, won, lost). No
  # assistant, no parts created — the lines are QuoteItems, edited in place.
  # `form` from quotes/edit:
  #   header fields; items[<id>]{description, quantity, unit_amount, part_id, delete}
  #   new_items[<n>]{description, quantity, unit_amount, part_id}
  #   parts[<part_id>][each_price]  — override; blank = sum of that part's lines
  # The breakdown (per-treatment make-up) on an edited item is left as it
  # was: the quote page shows the gap as "adjusted". Status is untouched —
  # a sent quote stays sent, but edited_at is stamped so the page can say
  # the customer hasn't seen this version.
  # ---------------------------------------------------------------------------
  def self.edit!(quote, form)
    raise Error, "#{quote.display_name} is still on the workbench — edit it there." if quote.in_workbench?
    form      = form.to_h.deep_stringify_keys
    items     = form["items"] || {}
    new_items = (form["new_items"] || {}).values.select { |n| n["description"].present? || n["unit_amount"].present? }
    part_ids  = quote.quote_items.map(&:part_id).compact.uniq

    Quote.transaction do
      quote.assign_attributes(
        title: form["title"], summary: form["summary"], notes: form["notes"],
        enquirer_name: form["enquirer_name"].presence, enquirer_email: form["enquirer_email"].presence
      )
      quote.valid_until       = form["valid_until"] if form["valid_until"].present?
      quote.minimum_per_piece = form["minimum_per_piece"] if form["minimum_per_piece"].present?

      quote.quote_items.each do |item|
        f = items[item.id.to_s] or next
        if f["delete"] == "1"
          item.destroy!
          next
        end
        part_id = f["part_id"].presence
        raise Error, "Line #{item.position + 1}: that part isn't on this quote" if part_id && !part_ids.include?(part_id)
        item.update!(description: f["description"], quantity: f["quantity"].to_i.nonzero? || 1,
                     unit_amount: f["unit_amount"].to_f.round(2), part_id: part_id)
      end
      new_items.each do |n|
        part_id = n["part_id"].presence
        raise Error, "New line: that part isn't on this quote" if part_id && !part_ids.include?(part_id)
        quote.quote_items.create!(description: n["description"], quantity: n["quantity"].to_i.nonzero? || 1,
                                  unit_amount: n["unit_amount"].to_f.round(2), part_id: part_id, breakdown: [])
      end
      quote.quote_items.reload
      raise Error, "A quote needs at least one line" if quote.quote_items.empty?

      # Each price follows the lines unless overridden — same rule as Save.
      overrides = form["parts"] || {}
      Part.where(id: part_ids).find_each do |part|
        each = overrides.dig(part.id.to_s, "each_price").presence&.to_d || quote.quoted_each_price(part)
        next if each.nil? || !each.positive?
        part.update!(each_price: each.round(2)) if part.each_price.to_d != each.round(2)
      end

      quote.edited_at = Time.current
      quote.save!
    end
    { success: true, quote: quote }
  end

  # Build operation_selection from the form: treatments come back as a JSON
  # string (the workbench edits them as JSON), extras are whatever the
  # proposal copied from the template. The card's Jig type box is the
  # reviewer's decision and WINS: it is written onto every treatment. (It
  # used to fill only blanks — but treatments copied from a template always
  # carry the template's jig, so changing the box did nothing.) A different
  # jig on one treatment has to be set in the treatments JSON, and only
  # survives if the box is left matching the proposal's jig for that part.
  def self.operation_selection_from(spec, proposed_jig: nil)
    treatments = spec["treatments"]
    treatments = JSON.parse(treatments) if treatments.is_a?(String) && treatments.present?
    treatments = Array(treatments).map { |t| t.to_h.deep_stringify_keys }
    if spec["jig_type"].present?
      changed = proposed_jig.present? && spec["jig_type"] != proposed_jig
      treatments.each do |t|
        t["selected_jig_type"] = spec["jig_type"] if changed || t["selected_jig_type"].blank? || t["selected_jig_type"] == proposed_jig
      end
    end
    extra = spec["operation_selection_extra"]
    extra = JSON.parse(extra) if extra.is_a?(String) && extra.present?
    (extra.to_h rescue {}).merge("treatments" => treatments)
  end
  private_class_method :operation_selection_from

  # Reference the quote's uploaded drawings from the part's file list (the
  # shape Part#upload_file writes), without re-uploading.
  def self.share_drawings!(quote, part, indexes = [])
    return if quote.drawings.blank?
    chosen = indexes.any? ? indexes.map { |i| quote.drawings[i] }.compact : quote.drawings
    data  = (part.customisation_data || {}).deep_dup
    files = data["files"] || []
    have  = files.map { |f| f["cloudinary_public_id"] }
    chosen.each do |d|
      next if have.include?(d["cloudinary_public_id"])
      files << {
        "cloudinary_public_id" => d["cloudinary_public_id"],
        "cloudinary_url"       => d["cloudinary_url"],
        "original_filename"    => d["original_filename"],
        "file_size_bytes"      => d["file_size_bytes"],
        "content_type"         => d["content_type"],
        "uploaded_at"          => d["uploaded_at"] || Time.current.iso8601,
        "source"               => "quote:#{quote.display_name}"
      }
    end
    data["files"] = files
    part.update!(customisation_data: data)
  end
  private_class_method :share_drawings!

  # ---------------------------------------------------------------------------

  def self.resolve_part!(customer, item, created_parts)
    if item[:part_id].present?
      return Part.find(item[:part_id])
    end
    return nil if item[:part_number].blank?

    number = item[:part_number].to_s
    issue  = item[:part_issue].presence || "A"
    existing = Part.matching(customer_id: customer.id, part_number: number, part_issue: issue).first
    return existing if existing

    spec = (item[:part] || {}).to_h.transform_keys(&:to_s)
    raise Error, "#{number}-#{issue} is not in HAMS for #{customer.name}; supply part: { ... } to create it" if spec.blank?

    op_sel = spec["operation_selection"].to_h.transform_keys(&:to_s)
    raise Error, "#{number}-#{issue}: part.operation_selection.treatments is required (with operation_id and selected_jig_type)" if op_sel["treatments"].blank?
    raise Error, "#{number}-#{issue}: part.jigging_location is required — the shop wants jigging decided at quote time" if spec["jigging_location"].blank?
    op_sel["aerospace_defense"] = spec["aerospace_defense"] if spec.key?("aerospace_defense")
    # Provenance, so a bad part can be traced to the template it copied.
    op_sel["created_by"]  = "ai"
    op_sel["cloned_from"] = spec["template_part_id"].presence || op_sel["cloned_from"].presence || "quote:#{item[:part_number]}"

    part = Part.new(
      customer: customer,
      part_number: number, part_issue: issue,
      description: spec["description"], specification: spec["specification"],
      material: spec["material"], specified_thicknesses: spec["specified_thicknesses"],
      special_instructions: spec["special_instructions"],
      process_type: spec["process_type"].presence || "anodising",
      each_price: item[:unit_amount].to_f,
      customisation_data: {
        "operation_selection" => op_sel,
        # Where/how it hangs. Free text for now; surfaced on the part page
        # and route card once those learn about it.
        "jigging" => { "location" => spec["jigging_location"], "decided_at" => "quote" }
      }
    )
    unless part.save
      raise Error, "Part #{number}-#{issue} failed validation: #{part.errors.full_messages.join('; ')}"
    end
    created_parts << part
    part
  end
  private_class_method :resolve_part!

  def self.attach!(part, file)
    return if part.upload_file(file)
    raise Error, "Drawing #{file.original_filename} failed to attach to #{part.display_name}: #{part.errors.full_messages.join('; ')}"
  end
  private_class_method :attach!

  # Base64 attachments in the run, in upload order, as RequestFile objects.
  def self.request_files(request)
    files = []
    request.messages.each do |msg|
      content = msg["content"]
      next unless content.is_a?(Array)
      content.each do |block|
        source = block["source"]
        next unless source&.dig("type") == "base64" && source["data"].present?
        media = source["media_type"].to_s
        ext = { "application/pdf" => "pdf", "image/jpeg" => "jpg", "image/png" => "png", "image/webp" => "webp" }[media] or next
        tf = Tempfile.new(["drawing", ".#{ext}"], binmode: true)
        tf.write(Base64.decode64(source["data"])); tf.flush
        files << RequestFile.new("drawing_#{files.length + 1}.#{ext}", media, tf)
      end
    end
    files
  end
  private_class_method :request_files

  def self.find_customer(name)
    return nil if name.blank?
    clean = name.strip
    Organization.where("LOWER(name) = ?", clean.downcase).first ||
      Organization.where("name ILIKE ?", "#{clean}%").first ||
      Organization.where("name ILIKE ?", "%#{clean}%").order(Arel.sql("LENGTH(name)")).first
  end
  private_class_method :find_customer
end
