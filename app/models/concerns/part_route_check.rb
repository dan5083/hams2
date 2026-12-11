# app/models/concerns/part_route_check.rb
#
# "Check the route against the drawing." A part created without a drawing
# (PO intake clones the customer's closest part and says PROCESS ASSUMED)
# carries a guessed route. When the drawing or the specification text turns
# up, PartRouteCheckJob reads it and PROPOSES what the part should be; a
# person reads the differences and accepts, and only then is anything
# changed. Nothing here writes a route the reviewer has not seen.
#
# Two rules keep it safe:
#
#   * The assistant proposes TREATMENTS, never operations. The route is
#     generated from the operation library by the same code the part form
#     uses (route_operations_for), so every operation carries library text.
#   * Regenerating is only possible while the part is unproven: nothing
#     released on it and nothing in the tanks (route_check_mode). A part we
#     have already processed is compare-only - the differences are shown,
#     and changing a route that has shipped is a person's decision.
#
# State lives in customisation_data, no migration:
#   customisation_data["route_check"]  - the current request / proposal:
#       status  pending | proposed | failed | accepted | dismissed
#       run_id, requested_at, requested_by, spec_text, withhold_files,
#       proposal, proposed_operations, error, accepted_at, accepted_by,
#       previous (the part as it was before an accepted regenerate)
#   operation_selection["route_checked"] - the stamp left by an accept:
#       { at, by, against, regenerated }
module PartRouteCheck
  extend ActiveSupport::Concern

  # operation_selection keys, besides treatments and the aero flag, that
  # steer which operations the library generates.
  ROUTE_EXTRA_KEYS = %w[selected_operations enp_strip_type selected_enp_alloy
                        selected_enp_heat_treatment selected_enp_pre_heat_treatment].freeze

  ROUTE_CHECK_FIELDS = {
    "specification"         => "Specification",
    "material"              => "Material",
    "specified_thicknesses" => "Specified thickness(es)",
    "special_instructions"  => "Special instructions"
  }.freeze

  ROUTE_CHECK_STALE_AFTER = 15.minutes
  ROUTE_CHECK_MAX_FILES   = 4

  # Same mapping as PartsController#determine_process_type.
  ROUTE_PROCESS_TYPES = {
    "stripping_only"             => "stripping",
    "electroless_nickel_plating" => "electroless_nickel_plating",
    "chemical_conversion"        => "chemical_conversion"
  }.freeze

  class_methods do
    # The operations the library generates for a set of treatments - the
    # part form's own path, run on a throwaway unsaved part.
    def route_operations_for(treatments:, aerospace_defense:, extra: {})
      mock = new
      mock.customisation_data = {
        "operation_selection" => extra.to_h.stringify_keys.slice(*ROUTE_EXTRA_KEYS).merge(
          "treatments"        => Array(treatments).to_json,
          "aerospace_defense" => aerospace_defense ? true : false
        )
      }
      mock.get_operations_with_auto_ops
    end

    # Operation objects -> the locked_operations shape (Part#auto_lock_for_editing!).
    def locked_operations_from(ops)
      ops.map.with_index(1) do |op, position|
        ocv = op.respond_to?(:ocv) ? op.ocv : nil
        {
          "id"               => op.id,
          "display_name"     => op.display_name,
          "operation_text"   => op.operation_text,
          "position"         => position,
          "specifications"   => op.respond_to?(:specifications) ? (op.specifications || "") : "",
          "vat_numbers"      => op.respond_to?(:vat_numbers) ? (op.vat_numbers || []) : [],
          "process_type"     => op.respond_to?(:process_type) ? (op.process_type || "manual") : "manual",
          "target_thickness" => op.respond_to?(:target_thickness) ? (op.target_thickness || 0) : 0,
          "auto_inserted"    => op.respond_to?(:auto_inserted?) ? op.auto_inserted? : false,
          "ocv"              => (ocv.respond_to?(:deep_stringify_keys) ? ocv.deep_stringify_keys : ocv),
          "alternates"       => (op.respond_to?(:alternates) ? op.alternates : nil).presence
        }.compact
      end
    end

    # Small, storable picture of a route for the side-by-side on the part page.
    def compact_operations(ops)
      ops.map do |op|
        { "id"   => op.id.to_s,
          "name" => (op.display_name.presence || op.id.to_s.titleize).to_s,
          "text" => op.operation_text.to_s.gsub(/\*+/, "").squish.truncate(160) }
      end
    end
  end

  # ── State ────────────────────────────────────────────────────────────

  def route_check
    customisation_data&.dig("route_check") || {}
  end

  def route_check_status
    route_check["status"]
  end

  def route_check_proposal
    route_check["proposal"] || {}
  end

  # A check is being read right now (and has not been running so long that
  # it has plainly died).
  def route_check_running?
    return false unless route_check_status == "pending"
    at = Time.zone.parse(route_check["requested_at"].to_s) rescue nil
    at.present? && at > ROUTE_CHECK_STALE_AFTER.ago
  end

  # The stamp an accepted check leaves: { "at", "by", "against", "regenerated" }.
  def route_checked
    operation_selection["route_checked"]
  end

  def route_checked?
    route_checked.present?
  end

  # ── What may be done to this part ────────────────────────────────────

  # Released before: the route has been run and shipped.
  def route_proven?
    works_orders.active.where("quantity_released > 0").exists?
  end

  # Open works orders whose load has physically entered the process (on
  # their own record, or on their group lead's).
  def route_in_process_works_orders
    works_orders.active.where(is_open: true).order(:number).select { |wo| wo.process_record_owner&.processing_started? }
  end

  # :regenerate - unproven, nothing in the tanks: an accepted proposal may
  #               rebuild the route.
  # :compare    - the differences are shown; the route is changed by hand.
  def route_check_mode
    route_proven? || route_in_process_works_orders.any? ? :compare : :regenerate
  end

  def route_check_mode_reason
    if route_proven?
      "this part has been released before"
    elsif (wos = route_in_process_works_orders).any?
      "#{wos.map(&:display_name).to_sentence} #{wos.one? ? 'is' : 'are'} already being processed"
    end
  end

  # Open works orders holding their OWN frozen record (contract review
  # answered or signed). A frozen record keeps the old route until it is
  # discarded, so accepting a regenerate offers to discard these.
  def route_check_frozen_works_orders
    works_orders.active.where(is_open: true).order(:number)
                .select { |wo| wo.process_record_owner&.id == wo.id && wo.operations_frozen? }
  end

  # PDFs and images on the part, newest last - what the assistant can read.
  # DWG/DXF cannot be sent.
  def route_check_file_candidates
    files.select do |f|
      type = f["content_type"].to_s.downcase
      f["cloudinary_url"].present? && (type == "application/pdf" || type.start_with?("image/"))
    end.last(ROUTE_CHECK_MAX_FILES)
  end

  # ── Requesting ───────────────────────────────────────────────────────

  # Marks the check pending and returns its run id; the caller enqueues
  # PartRouteCheckJob with it. A newer request supersedes an older one: the
  # job only stores a proposal whose run id is still current.
  def start_route_check!(user:, spec_text: nil, withhold_files: false)
    run_id = SecureRandom.hex(6)
    with_lock do
      data = (customisation_data || {}).deep_dup
      data["route_check"] = {
        "status"         => "pending",
        "run_id"         => run_id,
        "requested_at"   => Time.current.iso8601,
        "requested_by"   => { "id" => user&.id, "name" => user&.display_name },
        "spec_text"      => spec_text.to_s.strip.first(20_000).presence,
        "withhold_files" => withhold_files ? true : nil,
        "previous"       => data.dig("route_check", "previous")
      }.compact
      update_column(:customisation_data, data)
    end
    run_id
  end

  # Merge into the route_check state without running validations or the
  # operations lock - this is bookkeeping, not an edit. nil removes a key.
  def write_route_check!(attrs)
    with_lock do
      data = (customisation_data || {}).deep_dup
      data["route_check"] = (data["route_check"] || {}).merge(attrs.deep_stringify_keys).compact
      update_column(:customisation_data, data)
    end
  end

  def dismiss_route_check!(user)
    write_route_check!(status: "dismissed", dismissed_at: Time.current.iso8601,
                       dismissed_by: { "id" => user&.id, "name" => user&.display_name })
  end

  # ── Reading a proposal ───────────────────────────────────────────────

  # Field edits the proposal would make: [[label, current, proposed], ...].
  # A field the proposal leaves blank is "no change", never a blanking.
  def route_check_field_changes
    prop = route_check_proposal
    changes = ROUTE_CHECK_FIELDS.filter_map do |field, label|
      proposed = prop[field].to_s.strip
      next if proposed.blank? || proposed.squish == self[field].to_s.squish
      [label, self[field].to_s, proposed]
    end
    if prop.key?("aerospace_defense") && (prop["aerospace_defense"] ? true : false) != aerospace_defense?
      changes << ["Application type", aerospace_defense? ? "Aerospace/Defense" : "Standard",
                  prop["aerospace_defense"] ? "Aerospace/Defense" : "Standard"]
    end
    changes
  end

  def route_check_current_operations
    self.class.compact_operations(get_operations_with_auto_ops)
  end

  def route_check_proposed_operations
    Array(route_check["proposed_operations"])
  end

  # Does the proposal ask for the route itself to be rebuilt?
  def route_check_regenerates?
    route_check_proposal["verdict"] == "differs" && Array(route_check_proposal["treatments"]).any?
  end

  # What the assistant is told about the part as it stands.
  def route_check_brief
    treatments = parse_treatments_data
    template   = Part.find_by(id: operation_selection["cloned_from"])
    notes      = works_orders.active.order(created_at: :desc).limit(3)
                             .filter_map { |wo| "#{wo.display_name} (qty #{wo.quantity}): #{wo.booking_notes}" if wo.booking_notes.present? }
    ops = get_operations_with_auto_ops.map.with_index(1) { |op, i| "  #{i}. #{op.display_name.presence || op.id} [#{op.id}]" }

    <<~TXT
      PART AS HAMS HAS IT NOW
      id: #{id}
      customer: #{customer&.name} (id #{customer_id})
      part number / issue: #{part_number} / #{part_issue}
      description: #{description}
      specification: #{specification.presence || '(blank)'}
      material: #{material.presence || '(blank)'}
      specified_thicknesses: #{specified_thicknesses.presence || '(blank)'}
      special_instructions: #{special_instructions.presence || '(none)'}
      aerospace_defense: #{aerospace_defense?}
      created by: #{ai_clone? ? "the assistant, cloned from #{template ? "#{template.display_name} (#{template.customer&.name})" : 'an unknown template'}" : 'a person'}
      route proven (released before): #{route_proven?}

      operation_selection.treatments (the stored configuration):
      #{JSON.pretty_generate(treatments)}

      other operation_selection keys: #{operation_selection.slice(*ROUTE_EXTRA_KEYS).to_json}

      current route (#{ops.length} operations):
      #{ops.join("\n")}

      instructions that came with recent orders:
      #{notes.presence&.join("\n") || '(none)'}
    TXT
  end

  # ── Accepting ────────────────────────────────────────────────────────

  # Accept the proposal on the page.
  #
  #   verdict "matches" - nothing about the route changes; the part is
  #     stamped as checked (and, on an unproven part, the proposal's field
  #     corrections are applied).
  #   verdict "differs" - unproven parts only: the route is rebuilt from the
  #     proposed treatments via the operation library, the fields updated,
  #     and every open works order brought into line:
  #       - its own frozen record is discarded if listed in
  #         discard_works_order_ids (back to the contract review queue);
  #         left alone otherwise, and reported as still on the old route;
  #       - it leaves a process group whose route it no longer matches. A
  #         group lead holding a signed record cannot leave: that raises,
  #         and the whole accept rolls back.
  #     The part's remembered contract-review answers are cleared - they
  #     were about the old route.
  #
  # Returns { regenerated:, discarded: [...], ungrouped: [...], kept_old_route: [...] }.
  def apply_route_check!(user:, discard_works_order_ids: [])
    raise "There is no proposal waiting on #{display_name}" unless route_check_status == "proposed"
    prop       = route_check_proposal
    regenerate = route_check_regenerates?
    mode       = route_check_mode
    unless regenerate || prop["verdict"] == "matches"
      raise "The check could not tell whether the route is right - there is nothing to accept"
    end
    if regenerate && mode != :regenerate
      raise "#{display_name} cannot be regenerated: #{route_check_mode_reason}. Change the route by hand, or raise a new issue."
    end

    aero = prop.key?("aerospace_defense") ? (prop["aerospace_defense"] ? true : false) : aerospace_defense?
    if regenerate
      new_ops = self.class.route_operations_for(treatments: prop["treatments"], aerospace_defense: aero,
                                                extra: prop["operation_selection_extra"] || {})
      raise "The proposed treatments produce no operations - nothing was changed" if new_ops.empty?
    end

    discard_ids = Array(discard_works_order_ids).map(&:to_s)
    result      = { regenerated: regenerate, discarded: [], ungrouped: [], kept_old_route: [] }
    stamp       = { "id" => user&.id, "name" => user&.display_name }

    transaction do
      lock!
      data     = (customisation_data || {}).deep_dup
      sel      = data["operation_selection"] || {}
      previous = attributes.slice(*ROUTE_CHECK_FIELDS.keys, "process_type").merge("operation_selection" => sel.deep_dup)

      if regenerate
        sel = sel.except("treatments", "locked_operations", *ROUTE_EXTRA_KEYS)
                 .merge((prop["operation_selection_extra"] || {}).slice(*ROUTE_EXTRA_KEYS))
        sel["treatments"]        = Array(prop["treatments"]).to_json
        sel["aerospace_defense"] = aero
        sel["locked"]            = true
        sel["locked_operations"] = self.class.locked_operations_from(new_ops)
        data.delete("contract_review_memory")
        self.process_type = ROUTE_PROCESS_TYPES.fetch(Array(prop["treatments"]).first&.dig("type").to_s, "anodising")
      end

      sel["route_checked"] = { "at" => Time.current.iso8601, "by" => stamp["name"],
                               "against" => route_check["checked_against"], "regenerated" => regenerate }
      data["operation_selection"] = sel
      data["route_check"] = route_check.merge("status" => "accepted", "accepted_at" => Time.current.iso8601,
                                              "accepted_by" => stamp, "previous" => (regenerate ? previous : route_check["previous"])).compact
      self.customisation_data = data

      if mode == :regenerate
        ROUTE_CHECK_FIELDS.each_key do |field|
          proposed = prop[field].to_s.strip
          self[field] = proposed if proposed.present?
        end
      end
      save!
      @get_treatments = nil # memo was built from the old treatments

      realign_works_orders_after_regenerate!(user, discard_ids, result) if regenerate
    end
    result
  end

  private

  def realign_works_orders_after_regenerate!(user, discard_ids, result)
    fingerprint = process_fingerprint
    orders      = []

    works_orders.active.where(is_open: true).order(:number).each do |wo|
      orders << wo.customer_order

      if wo.process_record_owner&.id == wo.id && wo.operations_frozen?
        if discard_ids.include?(wo.id.to_s)
          wo.discard_process_record!(user, "Route regenerated from drawing/specification")
          result[:discarded] << wo.display_name
        else
          result[:kept_old_route] << wo.display_name
        end
      end

      wo.reload
      next unless wo.grouped? && wo.process_group.process_fingerprint != fingerprint
      group = wo.process_group
      name  = group.display_name
      group.remove_works_order!(wo) # raises with the reason if it cannot leave
      result[:ungrouped] << "#{wo.display_name} (was in #{name})"
    end

    # The order minimum depends on the treatments (chemical conversion only
    # = £125), so recompute the top-ups for the orders touched.
    orders.compact.uniq.each do |order|
      MinimumCharges.apply!(order)
    rescue StandardError => e
      Rails.logger.warn "[PartRouteCheck] minimum charges not recomputed for order #{order.number}: #{e.message}"
    end
  end
end
