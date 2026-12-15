class Part < ApplicationRecord
  # Drawing / specification check that proposes, and on acceptance rebuilds,
  # the route of a part created without a drawing. See the concern.
  include PartRouteCheck

  # Set by PartsController#create when copying; library_text_deviations
  # accepts the source part's text for an op as well as the library's.
  attr_accessor :copied_from

  belongs_to :customer, class_name: 'Organization'
  belongs_to :replaces, class_name: 'Part', optional: true

  has_many :works_orders, dependent: :restrict_with_error
  has_many :release_notes, through: :works_orders
  has_many :replaced_by, class_name: 'Part', foreign_key: :replaces_id, dependent: :nullify

  validates :part_number, presence: true
  validates :part_issue, presence: true
  validates :each_price, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :part_number, uniqueness: {
    scope: [:customer_id, :part_issue],
    case_sensitive: false,  # Case-insensitive uniqueness check
    message: "and issue must be unique per customer"
  }
  validate :validate_treatments
  validate :must_have_configured_treatments, unless: :locked_for_editing?
  validate :locked_operations_conform_to_library, on: :create
  validate :alloy_2014_stays_out_of_forbidden_vats, if: :route_or_material_changed?

  scope :enabled, -> { where(enabled: true) }
  scope :disabled, -> { where(enabled: false) }
  scope :for_customer, ->(customer) { where(customer: customer) }

  before_validation :normalize_part_details
  after_initialize :set_defaults, if: :new_record?
  after_create :disable_replaced_part
  after_save :validate_locked_operations_integrity, if: :locked_for_editing?

  def self.ensure(customer_id:, part_number:, part_issue:)
    find_or_create_by(
      customer_id: customer_id,
      part_number: part_number.upcase.strip,
      part_issue: part_issue.strip  # Preserve case
    )
  end

  def self.matching(customer_id: nil, part_number: nil, part_issue: nil)
    scope = all
    scope = scope.where(customer_id: customer_id) if customer_id
    scope = scope.where("UPPER(part_number) = ?", part_number.upcase.strip) if part_number
    scope = scope.where("UPPER(part_issue) = ?", part_issue.upcase.strip) if part_issue  # Case-insensitive search
    scope
  end

  def display_name
    "#{part_number}-#{part_issue}"
  end

  def can_be_deleted?
    works_orders.empty? && replaced_by.empty?
  end

  def enable!
    update!(enabled: true)
  end

  def disable!
    update!(enabled: false)
  end

  def active?
    enabled && customer&.active?
  end

  # Lock-in-and-edit feature methods
  def locked_for_editing?
    # Auto-lock existing parts (any persisted part) OR explicitly locked parts
    persisted? || customisation_data.dig("operation_selection", "locked") == true
  end

  def has_locked_operations_data?
    customisation_data.dig("operation_selection", "locked_operations").present?
  end

  def locked_operations
    return [] unless locked_for_editing?

    # If this is a persisted part but doesn't have locked operations data, auto-generate it
    if persisted? && !has_locked_operations_data?
      auto_lock_for_editing!
    end

    operations_data = customisation_data.dig("operation_selection", "locked_operations") || []

    operations_data.each_with_index do |op, index|
    end

    sorted_ops = operations_data.sort_by { |op| op["position"] || 0 }

    sorted_ops.each_with_index do |op, index|
    end

    sorted_ops
  end

  def auto_lock_for_editing!
    return false if has_locked_operations_data? # Already locked

    current_ops = get_operations_with_auto_ops

    # If no operations can be generated from the current configuration,
    # create a manual operations entry with current specification
    if current_ops.empty?
      current_ops = [
        OpenStruct.new(
          id: 'MANUAL_OPERATIONS',
          display_name: 'Manual Operations',
          operation_text: specification.presence || 'Enter operation details...',
          specifications: '',
          vat_numbers: [],
          process_type: process_type || 'manual',
          target_thickness: 0
        )
      ]
    end

    # Set up the locked operations structure
    self.customisation_data = customisation_data.dup || {}
    self.customisation_data["operation_selection"] ||= {}
    self.customisation_data["operation_selection"]["locked"] = true
    self.customisation_data["operation_selection"]["locked_operations"] = current_ops.map.with_index do |op, index|
      {
        "id" => op.id,
        "display_name" => op.display_name,
        "operation_text" => op.operation_text,
        "position" => index + 1,
        "specifications" => op.respond_to?(:specifications) ? (op.specifications || '') : '',
        "vat_numbers" => op.respond_to?(:vat_numbers) ? (op.vat_numbers || []) : [],
        "process_type" => op.respond_to?(:process_type) ? (op.process_type || 'manual') : 'manual',
        "target_thickness" => op.respond_to?(:target_thickness) ? (op.target_thickness || 0) : 0,
        "auto_inserted" => op.respond_to?(:auto_inserted?) ? op.auto_inserted? : false,
        "ocv" => op.respond_to?(:ocv) ? op.ocv : nil,
        "alternates" => (op.respond_to?(:alternates) ? op.alternates : nil).presence
      }.compact
    end

    save! if persisted?
    true
  end

  def lock_operations!
    current_ops = get_operations_with_auto_ops

    self.customisation_data = customisation_data.dup || {}
    self.customisation_data["operation_selection"] ||= {}
    self.customisation_data["operation_selection"]["locked"] = true
    self.customisation_data["operation_selection"]["locked_operations"] = current_ops.map.with_index do |op, index|
      {
        "id" => op.id,
        "display_name" => op.display_name,
        "operation_text" => op.operation_text,
        "position" => index + 1,
        "specifications" => op.specifications,
        "vat_numbers" => op.vat_numbers,
        "process_type" => op.process_type,
        "target_thickness" => op.target_thickness,
        "auto_inserted" => op.respond_to?(:auto_inserted?) ? op.auto_inserted? : false,
        "ocv" => op.respond_to?(:ocv) ? op.ocv : nil,
        "alternates" => (op.respond_to?(:alternates) ? op.alternates : nil).presence
      }.compact
    end
    save!
  end

  def update_locked_operation!(position, new_text)
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    operation = locked_ops.find { |op| op['position'] == position }

    if operation
      operation['operation_text'] = new_text
      self.customisation_data = customisation_data.dup
      save!
      true
    else
      false
    end
  end

  # Correct a locked operation's process_type in place, keeping its text
  # verbatim. Exists for exactly one job: manual ops that ARE a real process
  # family but were typed in as free text ("manual"), which blocks the
  # paperless? gate. Retyping e.g. a hand-entered chromic op as
  # 'chromic_anodising' lets the part go paperless without touching the
  # wording (so process fingerprints across sibling parts are unaffected).
  def set_locked_operation_process_type!(position, new_type)
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    operation = locked_ops.find { |op| op['position'] == position }
    return false unless operation

    operation['process_type'] = new_type.to_s
    self.customisation_data = customisation_data.dup
    save!
    true
  end

  # Re-resolve every locked operation's OCV spec for the part's CURRENT
  # aerospace flag. Locked ops carry the spec they were born with — a part
  # locked as commercial has hard anodise stored as thickness-only,
  # basis :general — and WorksOrder#resolve_ocv_spec treats an explicit spec
  # as the instruction, so flipping the flag alone changes nothing on the
  # record. Called from the aero toggle; safe to run from the console.
  #
  # Library spec by id first (so an anodise op keeps its own voltage
  # checkpoints), the pattern fallback for ops the library doesn't know
  # (custom text), nil for ops that record nothing. A live (unfrozen) WO
  # picks the change up on next render; frozen records are untouched.
  def reresolve_locked_ocv_specs!
    return false unless locked_for_editing? && has_locked_operations_data?

    library = searchable_library_operations.index_by(&:id)
    aero    = aerospace_defense?
    locked_operations.each do |op|
      lib  = library[op["id"]]
      spec = lib.respond_to?(:ocv) ? lib.ocv : nil
      spec ||= OperationLibrary::OcvSpecs.fallback_for(op["id"], op["operation_text"], aerospace_defense: aero)
      set_locked_operation_ocv!(op["position"], spec)
    end
    true
  end

  # Attach (or replace) an explicit OCV capture spec on a locked operation.
  # Manual/copied ops carry ocv: nil, so the paperless record renders their
  # legacy "Time ___ Temp ___" blanks with nothing to type into; an explicit
  # spec puts real capture fields on screen. Same spec shape the works order
  # engine consumes: {"fields" => [...], "optional" => [...], "required_if"
  # => {...}, "blank_as" => {...}, "basis" => "nadcap"}. Pass nil to clear.
  # NOTE: the resolved OCV spec is part of the process fingerprint - sibling
  # parts sharing a route must be given the IDENTICAL spec, and only
  # pre-freeze changes flow through to a live works order record.
  def set_locked_operation_ocv!(position, spec)
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    operation = locked_ops.find { |op| op['position'] == position }
    return false unless operation

    operation['ocv'] = spec.nil? ? nil : spec.deep_stringify_keys
    self.customisation_data = customisation_data.dup
    save!
    true
  end

  # ---------------------------------------------------------------------------
  # Alternate operations
  #
  # Some parts can run one step in more than one place - a hard anodise that
  # is fine in vat 5 or vat 2, each with its own ramp. The locked op stays
  # the PRIMARY instruction; "alternates" is an ordered list of complete
  # library ops that may be run INSTEAD of it. The operator picks which one
  # was actually run, per batch, on the works order (WorksOrder#choose_alternate!).
  #
  # Each alternate carries its own text and OCV spec - the two ramps have
  # different cycle lengths, so different voltage checkpoints - and freezes
  # into the process record alongside the primary. Only library ops qualify:
  # an alternate with no vat and no spec is just a note, and a note goes in
  # the primary text.
  # ---------------------------------------------------------------------------

  # Library ops that can stand in for the locked op at `position`: same
  # process family, nearest target thickness first. This is what the "add
  # alternate" search offers - so a 25μm hard anodise is only ever offered
  # other hard anodises, closest thickness at the top.
  def alternate_candidates_for(position)
    primary = locked_operations.find { |op| op["position"].to_i == position.to_i }
    return [] unless primary

    type = primary["process_type"].to_s
    return [] if type.blank? || type == "manual"

    existing_ids = [primary["id"], *Array(primary["alternates"]).map { |a| a["id"] }]
    target = primary["target_thickness"].to_f

    searchable_library_operations
      .select { |op| op.respond_to?(:process_type) && op.process_type == type }
      .reject { |op| existing_ids.include?(op.id) }
      .sort_by { |op| [((op.respond_to?(:target_thickness) ? op.target_thickness.to_f : 0) - target).abs, op.id] }
  end

  def add_alternate_operation!(position, operation_id)
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    operation = locked_ops.find { |op| op['position'].to_i == position.to_i }
    return false unless operation

    op = find_library_operation(operation_id)
    return false unless op
    # An alternate is a different way of doing the SAME step.
    return false if op.respond_to?(:process_type) && op.process_type.to_s != operation["process_type"].to_s

    alternates = Array(operation["alternates"])
    return false if op.id == operation["id"] || alternates.any? { |a| a["id"] == op.id }

    alternates << op.to_alternate_hash
    operation["alternates"] = alternates
    self.customisation_data = customisation_data.dup
    save!
    true
  end

  # `index` is 0-based within the alternates list (the primary is not in it).
  def remove_alternate_operation!(position, index)
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    operation = locked_ops.find { |op| op['position'].to_i == position.to_i }
    return false unless operation

    alternates = Array(operation["alternates"])
    return false unless alternates.delete_at(index.to_i)

    if alternates.empty?
      operation.delete("alternates")
    else
      operation["alternates"] = alternates
    end
    self.customisation_data = customisation_data.dup
    save!
    true
  end

  def update_alternate_operation!(position, index, new_text)
    return false unless locked_for_editing?
    return false if new_text.blank?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    operation = locked_ops.find { |op| op['position'].to_i == position.to_i }
    alternate = operation && Array(operation["alternates"])[index.to_i]
    return false unless alternate

    alternate["operation_text"] = new_text.strip
    self.customisation_data = customisation_data.dup
    save!
    true
  end

  def insert_operation_at(position, operation_text, display_name = nil)
    return false if operation_text.blank?

    insert_locked_operation(position, {
      "id" => "CUSTOM_OP_#{Time.current.to_i}_#{rand(1000)}",
      "display_name" => display_name.presence || "Custom Operation",
      "operation_text" => operation_text.strip,
      "specifications" => "",
      "vat_numbers" => [],
      "process_type" => "manual",
      "target_thickness" => 0,
      "auto_inserted" => false
    })
  end

  # Insert a known operation from the operations library, preserving its real
  # identity and metadata (specifications, process_type, target_thickness, etc.)
  # rather than creating a free-text custom operation. The display name and
  # operation text may be overridden (e.g. the user tweaked the prefilled text);
  # when omitted the library values are used verbatim.
  def insert_library_operation_at(position, operation_id, display_name_override = nil, operation_text_override = nil)
    op = find_library_operation(operation_id)
    return false unless op

    insert_locked_operation(position, {
      "id" => op.id,
      "display_name" => display_name_override.presence || op.display_name,
      "operation_text" => operation_text_override.presence || op.operation_text,
      "specifications" => op.respond_to?(:specifications) ? (op.specifications || "") : "",
      "vat_numbers" => op.respond_to?(:vat_numbers) ? (op.vat_numbers || []) : [],
      "process_type" => op.respond_to?(:process_type) ? (op.process_type || "manual") : "manual",
      "target_thickness" => op.respond_to?(:target_thickness) ? (op.target_thickness || 0) : 0,
      "auto_inserted" => false,
      "ocv" => op.respond_to?(:ocv) ? op.ocv&.deep_stringify_keys : nil
    })
  end

  # Resolve a single library operation by id from the same corpus the modal
  # search offers, so anything searchable is also insertable.
  def find_library_operation(operation_id)
    return nil if operation_id.blank?

    searchable_library_operations.find { |op| op.id == operation_id }
  end

  # Operations that can be manually inserted in locked editing mode: the
  # user-selectable process operations PLUS the common fixed support operations
  # (degrease, inspections, contract review, pack, unjig) that are normally
  # auto-inserted during sequence building and so never appear in
  # Operation.all_operations. Parameterised families (dye, sealing, stripping,
  # heat treatments, local treatments, masking, per-jig operations) are not yet
  # included here — they need enumerating across their option sets.
  def searchable_library_operations
    ops = Operation.all_operations(nil, aerospace_defense?).dup
    ops.concat(fixed_support_operations)
    ops.compact.uniq(&:id)
  end

  # Best-effort collection of the fixed (no-argument) support operations. Each
  # source is guarded so a missing library class or signature change degrades
  # gracefully rather than 500-ing the search.
  def fixed_support_operations
    ad = aerospace_defense?

    sources = []
    if defined?(OperationLibrary::ContractReviewOperations)
      sources << -> { OperationLibrary::ContractReviewOperations.get_contract_review_operation(aerospace_defense: ad) }
    end
    if defined?(OperationLibrary::InspectFinalInspectVatInspect)
      sources << -> { OperationLibrary::InspectFinalInspectVatInspect.get_incoming_inspection_operation }
      sources << -> { OperationLibrary::InspectFinalInspectVatInspect.get_vat_inspection_operation }
      sources << -> { OperationLibrary::InspectFinalInspectVatInspect.get_final_inspection_operation(operations_sequence: [], aerospace: ad) }
    end
    if defined?(OperationLibrary::ElectrolessNickelPlate)
      sources << -> { OperationLibrary::ElectrolessNickelPlate.test_piece_operation }
      sources << -> { OperationLibrary::ElectrolessNickelPlate.adhesion_bend_operation }
    end
    if defined?(OperationLibrary::DegreaseOperations)
      sources << -> { OperationLibrary::DegreaseOperations.get_degrease_operation(aerospace_defense: ad) }
    end
    sources << -> { OperationLibrary::JigUnjig.get_unjig_operation } if defined?(OperationLibrary::JigUnjig)
    sources << -> { OperationLibrary::PackOperations.get_pack_operation } if defined?(OperationLibrary::PackOperations)

    sources.flat_map do |source|
      begin
        Array(source.call)
      rescue => e
        Rails.logger.warn("fixed_support_operations skipped a source: #{e.class}: #{e.message}")
        []
      end
    end.compact
  end

  # Shared insertion logic for both custom and library operations: shift
  # existing operations down, insert the new operation hash at the requested
  # 1-based position, then persist and renumber.
  def insert_locked_operation(position, attributes)
    return false unless locked_for_editing?

    position = position.to_i
    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []

    locked_ops.each do |op|
      current_pos = op["position"].to_i
      op["position"] = current_pos + 1 if current_pos >= position
    end

    new_operation = attributes.merge("position" => position)

    insert_index = locked_ops.find_index { |op| op["position"].to_i > position } || locked_ops.length
    locked_ops.insert(insert_index, new_operation)

    self.customisation_data = customisation_data.dup
    self.customisation_data["operation_selection"]["locked_operations"] = locked_ops

    save!
    renumber_operations
    true
  rescue => e
    false
  end

  # Delete operation at specified position
  def delete_operation_at(position)
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    original_count = locked_ops.length

    # Remove the operation at this position
    locked_ops.reject! { |op| op["position"].to_i == position }

    # Check if operation was actually removed
    return false if locked_ops.length == original_count

    # Shift down operations after this position
    locked_ops.each do |op|
      current_pos = op["position"].to_i
      if current_pos > position
        op["position"] = current_pos - 1
      end
    end

    # Update atomically
    self.customisation_data = customisation_data.dup
    self.customisation_data["operation_selection"]["locked_operations"] = locked_ops

    save!
    renumber_operations # Ensure sequential numbering
    true
  rescue => e
    false
  end

 def reorder_operation(from_position, to_position)
    return false unless locked_for_editing?
    return false if from_position == to_position

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []

    # Find the operation to move
    moving_op = locked_ops.find { |op| op["position"].to_i == from_position }
    return false unless moving_op

    # Remove it temporarily
    locked_ops.delete(moving_op)

    # Adjust positions of other operations
    if from_position < to_position
      # Moving down - shift operations between old and new position up
      locked_ops.each do |op|
        current_pos = op["position"].to_i
        if current_pos > from_position && current_pos <= to_position
          op["position"] = current_pos - 1
        end
      end
    else
      # Moving up - shift operations between new and old position down
      locked_ops.each do |op|
        current_pos = op["position"].to_i
        if current_pos >= to_position && current_pos < from_position
          op["position"] = current_pos + 1
        end
      end
    end

    # Set new position and add back
    moving_op["position"] = to_position
    locked_ops << moving_op

    # Update atomically
    self.customisation_data = customisation_data.dup
    self.customisation_data["operation_selection"]["locked_operations"] = locked_ops

    save!
    renumber_operations # Ensure sequential numbering
    true
  rescue => e
    false
  end

 def renumber_operations
    return false unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []

    # Sort by current position (handle both string and integer positions)
    sorted_ops = locked_ops.sort_by { |op| op["position"].to_i }

    # Renumber sequentially starting from 1
    sorted_ops.each_with_index do |op, index|
      op["position"] = index + 1
    end

    # Update customisation_data atomically
    self.customisation_data = customisation_data.dup
    self.customisation_data["operation_selection"]["locked_operations"] = sorted_ops

    save!
    true
  rescue => e
    false
  end

  # Alloys that require an adhesion bend test on 4 test panels (ENP + aerospace/defense)
  ADHESION_BEND_TEST_ALLOYS = %w[
    aluminium
    steel
    stainless_steel
    316_stainless_steel
    stainless_steel_with_oxides
    cope_rolled_aluminium
    2000_series_alloys
  ].freeze

  ENP_TREATMENT_TYPES = %w[
    electroless_nickel_plating
    enp_medium_phosphorous
    enp_high_phosphorous
  ].freeze

  # ---------------------------------------------------------------------------
  # Shop-floor home sections (parts.home_sections, string[]).
  #
  # Which section boards this part's work is shown on. Two ingredients:
  #   - derived tags from the treatments: ENP, chromic and conversion work
  #     lives on its own self-contained board (each jigs for itself);
  #   - for hard/standard anodise work only, the shop of whichever section
  #     head (ShopSectionBoard::RELEASER_SHOPS) has released this part the
  #     most - ties go to the most recent release. That overrides the vat
  #     numbers in the op text, which list every vat the process CAN run in
  #     and so put one job on every shop's board.
  # An empty shop (nobody in RELEASER_SHOPS has released it yet) leaves the
  # boards on vat routing. Recomputed by ReleaseNote's after_commit.
  #
  # parts.home_shop_override (string, nullable) is the manual say-so: set
  # from the WO page (or the part page), it REPLACES the releaser rule for
  # the shop and survives every recompute. nil = automatic. Tags are never
  # overridable - they follow the treatments.
  # ---------------------------------------------------------------------------
  SECTION_TAGS_BY_TREATMENT = {
    "chromic_anodising"          => "chromic",
    "chemical_conversion"        => "chem_conv",
    "electroless_nickel_plating" => "enp",
    "enp_medium_phosphorous"     => "enp",
    "enp_high_phosphorous"       => "enp",
  }.freeze

  def computed_home_sections
    types = parse_treatments_data.map { |t| t["type"] }
    tags  = types.filter_map { |t| SECTION_TAGS_BY_TREATMENT[t] }.uniq
    shop  = home_shop_override.presence || releaser_shop if (types & ShopSectionBoard::SHOP_ROUTED_TREATMENTS).any?
    (tags + [shop]).compact.uniq
  end

  # The shop this part's hard/standard work is homed to, or nil (vat routing).
  def home_shop
    (Array(home_sections) & ShopSectionBoard::SHOP_ROUTED_SHOPS).first
  end

  # Does this part have any hard/standard anodise work to home?
  def shop_routable?
    (parse_treatments_data.map { |t| t["type"] } & ShopSectionBoard::SHOP_ROUTED_TREATMENTS).any?
  end

  # Manual homing. shop: a SHOP_ROUTED_SHOPS key, or blank to go back to
  # automatic (releaser rule). Rehomes immediately so the boards follow.
  def set_home_shop!(shop)
    shop = shop.presence
    if shop && !ShopSectionBoard::SHOP_ROUTED_SHOPS.include?(shop)
      raise ArgumentError, "Unknown shop #{shop.inspect}"
    end
    update_column(:home_shop_override, shop)
    rehome_from_releases!
  end

  def releaser_shop
    scope  = ReleaseNote.active.joins(:works_order)
                        .where(works_orders: { part_id: id },
                               issued_by_id: ShopSectionBoard::RELEASER_SHOPS.keys)
    counts = scope.group(:issued_by_id).count
    return nil if counts.empty?
    latest = scope.group(:issued_by_id).maximum(:number)
    top    = counts.max_by { |uid, n| [n, latest[uid].to_i] }.first
    ShopSectionBoard::RELEASER_SHOPS[top]
  end

  # update_column on purpose: derived state, not an edit - must not run
  # validations or trip the operations lock. Returns the sections.
  def rehome_from_releases!
    sections = computed_home_sections
    update_column(:home_sections, sections) if sections != Array(home_sections)
    sections
  end

  def requires_adhesion_bend_test?
    return false unless aerospace_defense?
    parse_treatments_data.any? do |t|
      ENP_TREATMENT_TYPES.include?(t["type"]) &&
        (ADHESION_BEND_TEST_ALLOYS.include?(t["selected_alloy"]) || t["selected_alloy"].blank?)
    end
  end

  # Get aerospace/defense flag from customisation data
  def aerospace_defense?
    operation_selection["aerospace_defense"] == true || operation_selection["aerospace_defense"] == "true"
  end

  # Get selected ENP post-heat treatment
  def selected_enp_heat_treatment
    operation_selection["selected_enp_heat_treatment"]
  end

  # Get selected ENP pre-heat treatment
  def selected_enp_pre_heat_treatment
    operation_selection["selected_enp_pre_heat_treatment"]
  end

  # Check if ENP post-heat treatment is selected
  def enp_heat_treatment_selected?
    selected_enp_heat_treatment.present? && selected_enp_heat_treatment != 'none'
  end

  # Check if ENP pre-heat treatment is selected
  def enp_pre_heat_treatment_selected?
    selected_enp_pre_heat_treatment.present? && selected_enp_pre_heat_treatment != 'none'
  end

  # ============================================================================
  # PAPERLESS
  # ============================================================================
  #
  # Whether a part's process record is kept on screen or on paper. Works
  # orders read this through WorksOrder#paperless_record?, which adds the
  # per-WO conditions (frozen / open / still to release).
  #
  # The rollout gate (per-process-family allow/block lists) is retired: as of
  # Aug 2026 every process family records digitally, so a part is paperless
  # whenever it has a route at all. A part with no operations has nothing to
  # record and stays false - freezing an empty route would be a record that
  # certifies nothing.
  #
  # Deliberately unmemoised: operation_selection is mutated and re-rendered
  # within a single request, and a memo here would answer from the route the
  # part had before the edit.
  def paperless?
    get_operations_with_auto_ops.any?
  end

  # Identity of the physical route, for process-group eligibility: two parts
  # may share a tank load (one process record) iff their fingerprints match.
  # Hashes what freezing snapshots - verbatim text and the RESOLVED OCV spec
  # (explicit or pattern fallback), in order - plus the aero flag (it steers
  # auto-op insertion and fallbacks).
  #
  # Deliberately NOT hashed:
  #   * op ids - custom ops carry CUSTOM_OP_<timestamp>_<rand> ids, unique per
  #     part, so identically-worded manual ops on two parts would never match.
  #     The operation TEXT is the canonical identity (OPERATION_FORMAT.md);
  #     two ops that read the same and record the same OCV are the same
  #     physical instruction.
  #   * the specification field - customer spec references differ between
  #     parts that run the same physical process, and spec stays per-WO on
  #     the release note and certificate.
  #
  # Computed live, never persisted - ops are generated dynamically, and a
  # stored hash would go stale the moment a treatment was edited. It is only
  # read at group create/join time, so the cost lands where it belongs.
  def process_fingerprint
    ops = get_operations_with_auto_ops.map do |op|
      ocv = op.try(:ocv)
      # Mirror WorksOrder#operation_snapshot: the fallback-resolved spec is
      # what the frozen record will demand, so it is what must be identical.
      if ocv.nil? && defined?(OperationLibrary::OcvSpecs)
        ocv = OperationLibrary::OcvSpecs.fallback_for(op.id, op.operation_text, aerospace_defense: aerospace_defense?)
      end
      entry = {
        "text" => op.operation_text,
        "ocv" => (ocv.respond_to?(:deep_stringify_keys) ? ocv.deep_stringify_keys : ocv)
      }
      # Alternates are part of the route: two parts where one may run in
      # vat 2 and the other may not are not the same physical instruction.
      alts = op.try(:alternates)
      if alts.present?
        entry["alternates"] = alts.map { |a| { "text" => a["operation_text"], "ocv" => a["ocv"] } }
      end
      entry
    end
    return nil if ops.empty?
    Digest::SHA256.hexdigest({ "aero" => aerospace_defense?, "ops" => ops }.to_json)
  end

  # Main method - get operations with correct ordering including water break test, foil verification, and ENP heat treatments
  def get_operations_with_auto_ops
    # If locked, return the locked operations as Operation-like objects
    if locked_for_editing? && customisation_data.dig("operation_selection", "locked_operations").present?
      return locked_operations.map do |op_data|
        # Create a simple operation-like object from stored data
        OpenStruct.new(
          id: op_data["id"],
          display_name: op_data["display_name"],
          operation_text: op_data["operation_text"],
          specifications: op_data["specifications"],
          vat_numbers: op_data["vat_numbers"] || [],
          process_type: op_data["process_type"],
          target_thickness: op_data["target_thickness"] || 0,
          auto_inserted?: op_data["auto_inserted"] || false,
          ocv: op_data["ocv"],
          alternates: op_data["alternates"]
        )
      end
    end

    # Original dynamic operation generation for unlocked parts
    treatments = get_treatments
    return [] if treatments.empty?

    sequence = []
    has_enp = treatments.any? { |t| t[:operation].process_type == 'electroless_nickel_plating' }
    has_anodising = treatments.any? { |t| ['standard_anodising', 'hard_anodising', 'chromic_anodising'].include?(t[:operation].process_type) }
    has_strip_only = treatments.any? { |t| t[:operation].process_type == 'stripping_only' }

    # Beginning ops (always first)
    safe_add_to_sequence(sequence, OperationLibrary::ContractReviewOperations.get_contract_review_operation(aerospace_defense: aerospace_defense?), "Contract Review")

    safe_add_to_sequence(sequence, OperationLibrary::InspectFinalInspectVatInspect.get_incoming_inspection_operation, "Incoming Inspection")

    # ENP Pre-Heat Treatment (before any treatment cycles)
    add_enp_pre_heat_treatment_if_selected(sequence) if has_enp

    # Treatment cycles (main processing) - each with their own jig
    treatments.each { |treatment| add_treatment_cycle(sequence, treatment, has_enp, aerospace_defense?) }

    # Post-treatment operations in correct order

    # 1. ENP Post-Heat Treatment (after all treatment cycles but before ENP Strip/Mask)
    add_enp_heat_treatment_if_selected(sequence) if has_enp

    # 2. ENP Strip/Mask operations (before final inspection!)
    add_enp_strip_mask_ops(sequence) if has_enp_strip_mask_operations?

    # 3. Final inspection (after all processing including masking removal and heat treatment)
    safe_add_to_sequence(sequence, OperationLibrary::InspectFinalInspectVatInspect.get_final_inspection_operation(operations_sequence: sequence, aerospace: aerospace_defense?), "Final Inspection")

    # 4. Pack (always last)
    safe_add_to_sequence(sequence, OperationLibrary::PackOperations.get_pack_operation, "Pack")

    # 5. Insert water break test if required (after degrease operations)
    if defined?(OperationLibrary::WaterBreakOperations)
      sequence = OperationLibrary::WaterBreakOperations.insert_water_break_test_if_required(
        sequence,
        aerospace_defense: aerospace_defense?
      )
    end

    # 6. Insert ENP quality ops (test piece + adhesion bend) if required
    if has_enp && defined?(OperationLibrary::ElectrolessNickelPlate)
      enp_treatment = treatments.find { |t| t[:operation].process_type == 'electroless_nickel_plating' }
      if enp_treatment
        alloy = enp_treatment[:treatment_data]["selected_alloy"]
        sequence = OperationLibrary::ElectrolessNickelPlate.insert_enp_quality_ops(sequence, alloy)
      end
    end

    # Remove any nil entries that might have been added
    sequence.compact
  end

  # Get treatments from nested structure.
  #
  # Memoised: the parts index Process Details cell calls anodising_types,
  # target_thicknesses and alloys, each of which routes through here, so without
  # the memo this rebuilds (and re-runs Operation.all_operations) three times per
  # row. Safe to cache on the instance because nothing mutates
  # operation_selection["treatments"] on a live record after first read — the
  # locked-operations editing paths write a different key. build_treatments
  # always returns an Array (never nil/false), so ||= memoises the empty case.
  def get_treatments
    @get_treatments ||= build_treatments
  end

  def build_treatments
    treatments_data = parse_treatments_data
    return [] if treatments_data.empty?

      Rails.logger.info "🔍 Part.get_operations_with_auto_ops aerospace_defense?: #{aerospace_defense?.inspect}"


    # Get operations with target thickness for ENP time interpolation
    target_thickness = get_enp_target_thickness_from_treatments(treatments_data)
    all_operations = Operation.all_operations(target_thickness, aerospace_defense?)

    treatments_data.map do |data|

      # Handle strip-only treatments
      if data["type"] == "stripping_only"

        # Create a mock stripping operation
        stripping_op = create_strip_only_operation(data)
        next unless stripping_op

        # Reconstruct masking data from masking_methods (due to data transformation in simulate_operations_with_auto_ops)
        masking_methods = data["masking_methods"] || {}
        masking_data = if masking_methods.any?
          {
            "enabled" => true,
            "methods" => masking_methods
          }
        else
          data["masking"] || {}
        end

        result = {
          operation: stripping_op,
          treatment_data: data,
          masking: masking_data,
          stripping: data["stripping"] || {},
          sealing: data["sealing"] || {},
          dye: data["dye"] || {},
          double_etch: 'none',
          ptfe: data["ptfe"] || {},
          local_treatment: data["local_treatment"] || {}
        }

        result
      else
        # Handle regular treatments
        operation = all_operations.find { |op| op.id == data["operation_id"] }
        next unless operation

        # Alternate routes picked on the treatment form ("this part may also
        # run as ..."): same process family only, and never the primary
        # itself. Attached to a dup so the shared library op isn't mutated.
        alt_ids = Array(data["alternate_operation_ids"]).map(&:to_s).uniq - [operation.id.to_s]
        if alt_ids.any?
          alts = alt_ids.filter_map { |aid| all_operations.find { |op| op.id == aid && op.process_type == operation.process_type } }
          if alts.any?
            operation = operation.dup
            operation.alternates = alts.map(&:to_alternate_hash)
          end
        end

        masking_data = data["masking"].present? ? data["masking"] : (data["masking_methods"].present? ? { "enabled" => true, "methods" => data["masking_methods"] } : {})

        {
          operation: operation,
          treatment_data: data,
          masking: masking_data,
          stripping: {
            enabled: data["stripping_enabled"] || false,
            type: data["stripping_method_secondary"] && data["stripping_method_secondary"] != 'none' ?
              (['nitric', 'metex_dekote'].include?(data["stripping_method_secondary"]) ? 'enp_stripping' : 'anodising_stripping') : nil,
            method: data["stripping_method_secondary"] && data["stripping_method_secondary"] != 'none' ? data["stripping_method_secondary"] : nil
          },
          sealing: data["sealing"].present? ? data["sealing"] : (data["sealing_method"] && data["sealing_method"] != 'none' ? { "enabled" => true, "type" => data["sealing_method"] } : {}),
          dye: data["dye"].present? ? data["dye"] : (data["dye_color"] && data["dye_color"] != 'none' ? { "enabled" => true, "color" => data["dye_color"] } : {}),
          double_etch: data["double_etch"].presence || 'auto',
          ptfe: data["ptfe"].present? ? data["ptfe"] : { "enabled" => data["ptfe_enabled"] || false },
          local_treatment: data["local_treatment"].present? ? data["local_treatment"] : (data["local_treatment_type"] && data["local_treatment_type"] != 'none' ? { "enabled" => true, "type" => data["local_treatment_type"] } : {})
        }
      end
    end.compact
  end

  def operation_selection
    customisation_data["operation_selection"] || {}
  end

  def operations_text
    get_operations_with_auto_ops.map.with_index(1) do |operation, index|
      "Operation #{index}: #{operation.operation_text}"
    end.join("\n\n")
  end

  def operations_summary
    ops = get_operations_with_auto_ops
    return "No operations selected" if ops.empty?
    ops.map(&:display_name).join(" → ")
  end

  # Class method for frontend preview with per-treatment jig support
  def self.simulate_operations_with_auto_ops(treatments_data, selected_jig_type = nil, selected_alloy = nil, selected_operations = nil, enp_strip_type = 'nitric', aerospace_defense = false, selected_enp_heat_treatment = nil, selected_enp_pre_heat_treatment = nil)
    return [] if treatments_data.blank?

    mock_part = new

    # Convert the JavaScript treatment data to the format expected by get_treatments
    formatted_treatments = treatments_data.map do |treatment|
      formatted_treatment = {
        "id" => treatment["id"] || treatment[:id],
        "type" => treatment["type"] || treatment[:type],
        "operation_id" => treatment["operation_id"] || treatment[:operation_id],
        "alternate_operation_ids" => treatment["alternate_operation_ids"] || treatment[:alternate_operation_ids] || [],
        "selected_alloy" => treatment["selected_alloy"] || treatment[:selected_alloy],
        "selected_material_type" => treatment["selected_material_type"] || treatment[:selected_material_type], # Add material type support
        "target_thickness" => treatment["target_thickness"] || treatment[:target_thickness],
        "selected_jig_type" => treatment["selected_jig_type"] || treatment[:selected_jig_type],
        "masking_methods" => treatment.dig("masking", "methods") || treatment["masking_methods"] || {},
        "stripping_type" => treatment["stripping_type"] || treatment[:stripping_type],
        "stripping_method" => treatment["stripping_method"] || treatment[:stripping_method]
      }

      # Handle the stripping data conversion - this is the key fix
      if treatment["stripping"] && treatment["stripping"]["enabled"]
        # Data coming from JavaScript preview (nested stripping hash)
        formatted_treatment["stripping_enabled"] = treatment["stripping"]["enabled"]
        formatted_treatment["stripping_method_secondary"] = treatment["stripping"]["method"]
      else
        # Data coming from form submission (flat structure)
        formatted_treatment["stripping_enabled"] = treatment["stripping_enabled"] || treatment[:stripping_enabled] || false
        formatted_treatment["stripping_method_secondary"] = treatment["stripping_method_secondary"] || treatment[:stripping_method_secondary] || 'none'
      end

      # Handle other modifiers
      if treatment["sealing"] && treatment["sealing"]["enabled"]
        formatted_treatment["sealing_method"] = treatment["sealing"]["type"]
      else
        formatted_treatment["sealing_method"] = treatment["sealing_method"] || treatment[:sealing_method] || 'none'
      end

      if treatment["dye"] && treatment["dye"]["enabled"]
        formatted_treatment["dye_color"] = treatment["dye"]["color"]
      else
        formatted_treatment["dye_color"] = treatment["dye_color"] || treatment[:dye_color] || 'none'
      end

      formatted_treatment["double_etch"] = treatment["double_etch"] || treatment[:double_etch] || 'auto'

      if treatment["ptfe"]
        formatted_treatment["ptfe_enabled"] = treatment["ptfe"]["enabled"] || false
      else
        formatted_treatment["ptfe_enabled"] = treatment["ptfe_enabled"] || treatment[:ptfe_enabled] || false
      end

      if treatment["local_treatment"] && treatment["local_treatment"]["enabled"]
        formatted_treatment["local_treatment_type"] = treatment["local_treatment"]["type"]
      else
        formatted_treatment["local_treatment_type"] = treatment["local_treatment_type"] || treatment[:local_treatment_type] || 'none'
      end

      formatted_treatment
    end

    mock_part.customisation_data = {
      "operation_selection" => {
        "treatments" => formatted_treatments.to_json,
        "selected_operations" => selected_operations || [],
        "enp_strip_type" => enp_strip_type,
        "aerospace_defense" => aerospace_defense,
        "selected_enp_heat_treatment" => selected_enp_heat_treatment,
        "selected_enp_pre_heat_treatment" => selected_enp_pre_heat_treatment
      }
    }

    # Use the ordering from the instance method - this will now use the fixed symbol key logic
    mock_part.get_operations_with_auto_ops.map do |operation|
      {
        id: operation.id,
        display_name: operation.display_name,
        operation_text: operation.operation_text,
        auto_inserted: operation.auto_inserted?
      }
    end
  end

  # ENP Strip Mask - check if selected operations include ENP strip/mask ops
  def has_enp_strip_mask_operations?
    enp_ids = ['ENP_MASK', 'ENP_MASKING_CHECK', 'ENP_STRIP_NITRIC', 'ENP_STRIP_METEX', 'ENP_STRIP_MASKING', 'ENP_MASKING_CHECK_FINAL']
    selected_ops = parse_selected_operations
    selected_ops.any? { |id| enp_ids.include?(id) }
  end

  # Helper methods for operation selection criteria (for views/forms)
  def anodising_types
    treatments = get_treatments
    treatments.map { |t| t[:operation].process_type }.uniq
  end

  def target_thicknesses
    treatments = get_treatments
    treatments.map { |t| t[:operation].target_thickness }.compact.uniq.sort
  end

  def alloys
    treatments = get_treatments
    treatments.flat_map { |t| t[:operation].alloys }.uniq
  end

  def anodic_classes
    treatments = get_treatments
    treatments.flat_map { |t| t[:operation].anodic_classes }.uniq
  end

  def selected_operations
    parse_selected_operations
  end

  # Get operations formatted for copying to a new part
  def operations_for_copying
    operations = get_operations_with_auto_ops
    return [] if operations.empty?

    operations.map.with_index do |operation, index|
      {
        id: operation.id,
        display_name: operation.display_name,
        operation_text: operation.operation_text,
        position: index + 1,
        specifications: operation.respond_to?(:specifications) ? (operation.specifications || '') : '',
        vat_numbers: operation.respond_to?(:vat_numbers) ? (operation.vat_numbers || []) : [],
        process_type: operation.respond_to?(:process_type) ? (operation.process_type || 'manual') : 'manual',
        target_thickness: operation.respond_to?(:target_thickness) ? (operation.target_thickness || 0) : 0,
        auto_inserted: operation.respond_to?(:auto_inserted?) ? operation.auto_inserted? : false,
        alternates: (operation.respond_to?(:alternates) ? operation.alternates : nil).presence
      }.compact
    end
  end

  # Check if part has operations that can be copied
  def has_copyable_operations?
    get_operations_with_auto_ops.any?
  end

    # Check if part has operations that can be copied
  def has_copyable_operations?
    get_operations_with_auto_ops.any?
  end


 # Technical Drawing/photo Methods
  def files
  customisation_data&.dig("files") || []
end

def has_files?
  files.any?
end

# Picture/drawing present? file_cloudinary_ids is a first-class array column,
# so this is a pure in-memory check on the already-loaded row (no jsonb dig,
# no extra query).
def has_image?
  file_cloudinary_ids.present?
end

# True if any treatment on the part has dye enabled. Reads the raw treatments
# jsonb via parse_treatments_data — deliberately NOT get_treatments — so it
# never loads the Operation library. Handles both storage shapes: the nested
# { "enabled" => ..., "color" => ... } hash from the JS preview path and the
# flat "dye_color" string from form submission.
def dyed?
  parse_treatments_data.any? do |t|
    dye = t["dye"]
    (dye.is_a?(Hash) && (dye["enabled"] || dye["color"].present?)) ||
      (t["dye_color"].present? && t["dye_color"] != "none")
  end
end

# The distinct dye colours across the part's treatments, for display. Same
# two-shape handling as dyed?.
def dye_colours
  parse_treatments_data.filter_map do |t|
    dye = t["dye"]
    (dye.is_a?(Hash) && dye["color"].presence) ||
      (t["dye_color"].presence unless t["dye_color"] == "none")
  end.uniq
end

def upload_file(uploaded_file)
  return false unless uploaded_file.present?

  begin
    # Create folder structure similar to NCRs
    # Use customer slug and part number for organization
    customer_slug = customer.name.parameterize
    part_slug = "#{part_number}-#{part_issue}".parameterize

    folder_path = "parts/#{customer_slug}/#{part_slug}"

    # Generate filename prefix with timestamp
    timestamp = Time.current.strftime('%Y%m%d_%H%M%S')
    filename_prefix = "#{part_number}_#{part_issue}_#{timestamp}".parameterize

    # Upload to Cloudinary using the same service as NCRs
    upload_result = CloudinaryService.upload_file(
      uploaded_file,
      folder_path,
      filename_prefix: filename_prefix
    )

    # Store metadata in JSONB (following NCR pattern)
    file_metadata = {
      "cloudinary_public_id" => upload_result[:public_id],
      "cloudinary_url" => upload_result[:secure_url],
      "original_filename" => upload_result[:filename],
      "file_size_bytes" => upload_result[:size],
      "content_type" => upload_result[:content_type],
      "uploaded_at" => Time.current.iso8601
    }

    # Initialize files array if needed
    self.customisation_data = customisation_data.dup || {}
    self.customisation_data["files"] ||= []
    self.customisation_data["files"] << file_metadata

    save!

    Rails.logger.info "Successfully uploaded file for Part #{display_name}: #{upload_result[:public_id]}"
    true

  rescue CloudinaryService::CloudinaryError => e
    Rails.logger.error "Failed to upload file for Part #{display_name}: #{e.message}"
    errors.add(:base, "File upload failed: #{e.message}")
    false
  rescue => e
    Rails.logger.error "Unexpected error uploading file for Part #{display_name}: #{e.message}"
    errors.add(:base, "File upload failed: #{e.message}")
    false
  end
end

def delete_file(index)
  return false if index < 0 || index >= files.length

  file_to_delete = files[index]
  cloudinary_public_id = file_to_delete["cloudinary_public_id"]

  begin
    # Delete from Cloudinary first (following NCR pattern). The stored URL
    # tells the service whether this is an image or raw asset - without it
    # destroy() was sent 'auto' and silently deleted nothing.
    if cloudinary_public_id.present?
      CloudinaryService.delete_file(cloudinary_public_id, url: file_to_delete["cloudinary_url"])
      Rails.logger.info "Deleted Cloudinary file for Part #{display_name}: #{cloudinary_public_id}"
    end
  rescue => e
    Rails.logger.error "Failed to delete Cloudinary file: #{e.message}"
    # Continue with metadata deletion even if Cloudinary deletion fails
  end

  # Remove from files array
  self.customisation_data = customisation_data.dup || {}
  self.customisation_data["files"] ||= []
  self.customisation_data["files"].delete_at(index)

  save!
  true
rescue => e
  Rails.logger.error "Failed to delete file for Part #{display_name}: #{e.message}"
  errors.add(:base, "File deletion failed: #{e.message}")
  false
end

def file_display_name(index)
  file = files[index]
  return nil unless file

  file["original_filename"] || "File #{index + 1}"
end

def file_size_formatted(index)
  file = files[index]
  return nil unless file

  bytes = file["file_size_bytes"].to_i
  if bytes < 1024
    "#{bytes} bytes"
  elsif bytes < 1_048_576
    "#{(bytes / 1024.0).round(1)} KB"
  else
    "#{(bytes / 1_048_576.0).round(1)} MB"
  end
end

def generate_file_download_url(index)
  file = files[index]
  return nil unless file

  cloudinary_public_id = file["cloudinary_public_id"]
  return nil unless cloudinary_public_id.present?

  begin
    # Same method as NCRs; the stored URL fixes the resource type and format
    # (PDFs are image resources now, so the name alone can't tell).
    CloudinaryService.generate_download_url(cloudinary_public_id, url: file["cloudinary_url"])
  rescue => e
    Rails.logger.error "Failed to generate download URL for Part #{display_name} file #{index}: #{e.message}"
    nil
  end
end

# ---------------------------------------------------------------------------
# File previews (drawing thumbnails on the part page)
#
# Cloudinary renders PDFs and images on the fly via URL transformations, so a
# thumbnail costs nothing to store: we take the secure_url we already keep in
# customisation_data["files"] and splice a transformation segment in after
# "/image/upload/". Only files delivered as Cloudinary "image" resources can
# be transformed - a PDF that was uploaded as resource_type "raw" (URL
# contains "/raw/upload/") has no rendered preview, and DWG/DXF never do.
# Those simply get no thumbnail and stay in the files list as before.
# ---------------------------------------------------------------------------

PREVIEWABLE_EXTENSIONS = %w[pdf png jpg jpeg gif webp].freeze

def file_pdf?(index)
  file = files[index]
  return false unless file

  file["content_type"].to_s.downcase == "application/pdf" ||
    file["original_filename"].to_s.downcase.end_with?(".pdf")
end

def file_previewable?(index)
  file = files[index]
  return false unless file.is_a?(Hash)
  return false unless file["cloudinary_url"].to_s.include?("/image/upload/")

  content_type = file["content_type"].to_s.downcase
  ext = File.extname(file["original_filename"].to_s).delete(".").downcase

  content_type.start_with?("image/") ||
    content_type == "application/pdf" ||
    PREVIEWABLE_EXTENSIONS.include?(ext)
end

# Indexes into #files for every file that can be rendered as a thumbnail,
# in upload order (so the first drawing uploaded is the front of the stack).
def previewable_file_indexes
  files.each_index.select { |i| file_previewable?(i) }
end

def has_previewable_files?
  previewable_file_indexes.any?
end

# The file to show when there's room for one: the LAST previewable upload.
# Convention, not schema - the office puts the photo/thumbnail on after the
# drawings, so "most recent" is "the one meant to be seen". Section boards
# use this; the works order page shows the whole stack newest-first, so it
# leads with the same file.
def thumbnail_file_index
  previewable_file_indexes.last
end

# Small padded JPG of the file (page 1 for PDFs) for the tilted thumbnail.
def file_thumbnail_url(index, width: 240)
  return nil unless file_previewable?(index)

  height = (width * 1.35).round
  transformation = [
    ("pg_1" if file_pdf?(index)),
    "w_#{width}",
    "h_#{height}",
    "c_pad",
    "b_white",
    "f_jpg",
    "q_auto"
  ].compact.join(",")

  cloudinary_transformed_url(files[index]["cloudinary_url"], transformation)
end

# What the modal shows. Images get a large auto-quality render; PDFs get the
# original document so every page is available in the browser's viewer.
def file_preview_url(index)
  return nil unless file_previewable?(index)

  url = files[index]["cloudinary_url"]
  return url if file_pdf?(index)

  cloudinary_transformed_url(url, "w_1600,c_limit,f_auto,q_auto")
end


  private

  def cloudinary_transformed_url(url, transformation)
    return nil if url.blank?

    url.sub("/image/upload/", "/image/upload/#{transformation}/")
  end

  def must_have_configured_treatments
    # Skip for existing parts
    return if persisted?

    # Skip if this is a copy operation (flag set by controller)
    return if respond_to?(:skip_treatment_validation?) && skip_treatment_validation?

    treatments_data = parse_treatments_data

    # Must have at least one treatment
    if treatments_data.empty?
      errors.add(:base, "Must configure at least one treatment before creating the part")
      return
    end

    # Each treatment must have an operation selected (or be a valid strip-only)
    valid_treatments = treatments_data.select do |treatment|
      if treatment["type"] == "stripping_only"
        treatment["stripping_method"].present?
      elsif treatment["type"] == "chemical_conversion"
        true  # Chemical conversion doesn't need operation selection
      else
        treatment["operation_id"].present?
      end
    end

    if valid_treatments.empty?
      errors.add(:base, "Must select operations for configured treatments before creating the part")
    end
  end

  # Create a mock stripping operation for strip-only treatments
  def create_strip_only_operation(treatment_data)
    return nil unless defined?(OperationLibrary::Stripping)

    stripping_type = treatment_data["stripping_type"] || "general_stripping"
    stripping_method = treatment_data["stripping_method"] || "E28"

    # Get the stripping operation text
    stripping_operation = OperationLibrary::Stripping.get_stripping_operation(stripping_type, stripping_method, aerospace_defense: aerospace_defense?)
    return nil unless stripping_operation

    # Create a mock operation for strip-only treatments
    Operation.new(
      id: 'STRIPPING',
      process_type: 'stripping_only',
      operation_text: stripping_operation.operation_text,
      specifications: stripping_operation.specifications,
      alloys: [],
      anodic_classes: [],
      target_thickness: 0,
      vat_numbers: []
    )
  end

  # Parse treatments data safely
  def parse_treatments_data
    treatments_raw = operation_selection["treatments"]
    return [] if treatments_raw.blank?

    if treatments_raw.is_a?(String)
      JSON.parse(treatments_raw)
    elsif treatments_raw.is_a?(Array)
      treatments_raw
    else
      []
    end
  rescue JSON::ParserError => e
    []
  end

  # Parse selected operations safely
  def parse_selected_operations
    selected_ops_raw = operation_selection["selected_operations"]
    return [] if selected_ops_raw.blank?

    if selected_ops_raw.is_a?(String)
      JSON.parse(selected_ops_raw)
    elsif selected_ops_raw.is_a?(Array)
      selected_ops_raw
    else
      []
    end
  rescue JSON::ParserError => e
    []
  end

  # Helper method to safely add operations to sequence with nil checking
  def safe_add_to_sequence(sequence, operation, description)
    if operation.nil?
    else
      sequence << operation
    end
  end

  # Add ENP pre-heat treatment if selected (before jigging)
  def add_enp_pre_heat_treatment_if_selected(sequence)
    return unless enp_pre_heat_treatment_selected?
    return unless defined?(OperationLibrary::EnpHeatTreatments)

    pre_heat_treatment = OperationLibrary::EnpHeatTreatments.get_heat_treatment_operation(selected_enp_pre_heat_treatment, aerospace_defense: aerospace_defense?)
    if pre_heat_treatment
      # Create a duplicate with modified text to indicate it's pre-heat
      pre_heat_op = Operation.new(
        id: "PRE_#{pre_heat_treatment.id}",
        process_type: 'enp_pre_heat_treatment',
        operation_text: "**Pre-Heat:** #{pre_heat_treatment.operation_text}",
        specifications: pre_heat_treatment.specifications
      )
      safe_add_to_sequence(sequence, pre_heat_op, "ENP Pre-Heat Treatment")
    else
    end
  end

  # Add ENP post-heat treatment if selected (after unjig)
  def add_enp_heat_treatment_if_selected(sequence)
    return unless enp_heat_treatment_selected?
    return unless defined?(OperationLibrary::EnpHeatTreatments)

    heat_treatment = OperationLibrary::EnpHeatTreatments.get_heat_treatment_operation(selected_enp_heat_treatment, aerospace_defense: aerospace_defense?)
    if heat_treatment
      # Create a duplicate with modified text to indicate it's post-heat
      post_heat_op = Operation.new(
        id: "POST_#{heat_treatment.id}",
        process_type: 'enp_post_heat_treatment',
        operation_text: "**Post-Heat:** #{heat_treatment.operation_text}",
        specifications: heat_treatment.specifications
      )
      safe_add_to_sequence(sequence, post_heat_op, "ENP Post-Heat Treatment")
    else
    end
  end

  # Standard treatment cycle with per-treatment jig support and corrected stripping sequence
  def add_treatment_cycle(sequence, treatment, has_enp, aerospace_defense = false)
    op = treatment[:operation]
    treatment_data = treatment[:treatment_data]
    masking = treatment[:masking]
    stripping = treatment[:stripping]
    sealing = treatment[:sealing]
    dye = treatment[:dye]
    double_etch = treatment[:double_etch]
    ptfe = treatment[:ptfe]
    local_treatment = treatment[:local_treatment]

    # Get jig type for this specific treatment
    treatment_jig_type = treatment_data["selected_jig_type"]

    # Get alloy/material for treatments to determine degrease requirement
    selected_alloy = if op.process_type == 'electroless_nickel_plating'
                      get_selected_enp_alloy_for_treatment_data(treatment_data)
                    elsif op.process_type == 'chemical_conversion'
                      get_selected_material_for_pretreatment(op, treatment_data)
                    else
                      nil
                    end

    # Handle strip-only treatments
    if op.process_type == 'stripping_only'
      add_strip_only_cycle(sequence, op, treatment_data, treatment_jig_type, masking, aerospace_defense)
      return
    end

    # ENP has special workflow - no masking/stripping/dye/PTFE modifiers
    if op.process_type == 'electroless_nickel_plating'
      add_enp_cycle(sequence, op, treatment_data, treatment_jig_type, aerospace_defense)
      return
    end

    # Standard anodising/chemical conversion cycle
    # 1. Masking
    if masking["enabled"] && masking["methods"].present?
      safe_add_to_sequence(sequence, OperationLibrary::Masking.get_masking_operation(masking["methods"]), "Masking")
      safe_add_to_sequence(sequence, OperationLibrary::Masking.get_masking_inspection_operation, "Masking Inspection")
    end

    # 2. Jig - USE TREATMENT-SPECIFIC JIG TYPE
    safe_add_to_sequence(sequence, OperationLibrary::JigUnjig.get_jig_operation(treatment_jig_type), "Jig")

    # 3. VAT Inspection (before degrease in each cycle)
    if needs_degrease?(op, selected_alloy)
      safe_add_to_sequence(sequence, OperationLibrary::InspectFinalInspectVatInspect.get_vat_inspection_operation, "VAT Inspection")
    end

    # 4. Degrease + rinse (conditional based on alloy for ENP)
    if needs_degrease?(op, selected_alloy)
      degrease = OperationLibrary::DegreaseOperations.get_degrease_operation(aerospace_defense: aerospace_defense)
      safe_add_to_sequence(sequence, degrease, "Degrease")
      safe_add_to_sequence(sequence, get_rinse(degrease, has_enp, masking), "Rinse after Degrease")
    end

    # 5. Stripping + rinse (MOVED BEFORE PRETREATMENTS for anodising cycles)
    if stripping[:enabled] && stripping[:type].present? && stripping[:method].present? && is_anodising?(op)
      strip_op = OperationLibrary::Stripping.get_stripping_operation(stripping[:type], stripping[:method], aerospace_defense: aerospace_defense)
      safe_add_to_sequence(sequence, strip_op, "Stripping")
      safe_add_to_sequence(sequence, get_rinse(strip_op, has_enp, masking), "Rinse after Stripping")
    end

    # 5.5. Double and etch + cascade rinses (anodising only), before the DeOx.
    # 'auto' resolves to normal when the treatment is dyed and the part is not
    # aerospace/defence; an explicit normal/matte/none on the card always wins.
    if is_anodising?(op)
      finish = OperationLibrary::DoubleAndEtch.resolve_finish(
        double_etch,
        dyed: treatment_dyed?(dye),
        aerospace_defense: aerospace_defense
      )
      if finish
        OperationLibrary::DoubleAndEtch.operations_for(finish, aerospace_defense: aerospace_defense).each do |de_op|
          safe_add_to_sequence(sequence, de_op, "Double and Etch")
          safe_add_to_sequence(sequence, get_rinse(de_op, has_enp, masking), "Rinse after Double and Etch")
        end
      end
    end

    # 6. Pretreatments + rinses (NOW AFTER STRIPPING for anodising)
    if needs_pretreatment?(op)
      # Get the appropriate material for pretreatment sequence
      selected_material = get_selected_material_for_pretreatment(op, treatment_data)
      pretreatments = OperationLibrary::Pretreatments.get_pretreatment_sequence([op], selected_material, aerospace_defense: aerospace_defense)
      pretreatments.each do |pretreat|
        safe_add_to_sequence(sequence, pretreat, "Pretreatment")
        safe_add_to_sequence(sequence, get_rinse(pretreat, has_enp, masking), "Rinse after Pretreatment") unless pretreat.process_type == 'rinse'
      end
    end

    # 7. Stripping + rinse (FOR NON-ANODISING processes - keep in original position)
    if stripping["enabled"] && stripping["type"].present? && stripping["method"].present? && !is_anodising?(op)
      strip_op = OperationLibrary::Stripping.get_stripping_operation(stripping["type"], stripping["method"], aerospace_defense: aerospace_defense)
      safe_add_to_sequence(sequence, strip_op, "Stripping")
      safe_add_to_sequence(sequence, get_rinse(strip_op, has_enp, masking), "Rinse after Stripping")
    end

    # 8. Main operation + rinse
    safe_add_to_sequence(sequence, op, "Main Operation")
    safe_add_to_sequence(sequence, get_rinse(op, has_enp, masking), "Rinse after Main Operation")

    # 9. Dye + rinse (for anodising operations only)
    if dye["enabled"] && dye["color"].present? && is_anodising?(op)
      dye_op = OperationLibrary::Dye.get_dye_operation(dye["color"], aerospace_defense: aerospace_defense)
      if dye_op
        safe_add_to_sequence(sequence, dye_op, "Dye")
        safe_add_to_sequence(sequence, get_rinse(dye_op, has_enp, masking), "Rinse after Dye")
      end
    end

    # 10. Sealing + rinse
    if sealing["enabled"] && sealing["type"].present? && is_anodising?(op)
      seal_op = OperationLibrary::Sealing.get_sealing_operation(sealing["type"], aerospace_defense: aerospace_defense?)
      if seal_op
        safe_add_to_sequence(sequence, seal_op, "Sealing")
        safe_add_to_sequence(sequence, get_rinse(seal_op, has_enp, masking), "Rinse after Sealing")
      end
    end

    # 11. PTFE + rinse (for anodising operations only, after sealing)
    if ptfe["enabled"] && is_anodising?(op)
      ptfe_op = OperationLibrary::Ptfe.get_ptfe_operation
      if ptfe_op
        safe_add_to_sequence(sequence, ptfe_op, "PTFE")
        safe_add_to_sequence(sequence, get_rinse(ptfe_op, has_enp, masking), "Rinse after PTFE")
      end
    end

    # 12. Unjig
    safe_add_to_sequence(sequence, OperationLibrary::JigUnjig.get_unjig_operation, "Unjig")

    # 13. Masking removal - simplified logic
    if masking["enabled"] && masking["methods"].present?
      if OperationLibrary::Masking.masking_removal_required?(masking["methods"])
        OperationLibrary::Masking.get_masking_removal_operations.each do |removal_op|
          safe_add_to_sequence(sequence, removal_op, "Masking Removal")
        end
      end
    end

    # 13.5. Foil verification (for anodising treatments if aerospace/defense)
    # Positioned AFTER unjig (step 12) and masking removal/unmask check (step 13):
    # auditors require that it does not appear before sealing. Kept INSIDE
    # add_treatment_cycle so we generate one foil verification per anodic treatment
    # rather than one per job (a single end-of-job FINAL_INSPECT would only ever
    # yield one). When masking removal isn't required this lands directly after unjig.
    if is_anodising?(op) && aerospace_defense?
      foil_verification_op = OperationLibrary::FoilVerification.get_foil_verification_operation_for_treatment(op.process_type)
      safe_add_to_sequence(sequence, foil_verification_op, "Foil Verification")
    end

    # 14. Local treatment (after masking removal, only for anodising operations)
    if local_treatment["enabled"] && local_treatment["type"].present? && is_anodising?(op)
      local_treatment_op = OperationLibrary::LocalTreatment.get_local_treatment_operation(local_treatment["type"])
      if local_treatment_op
        safe_add_to_sequence(sequence, local_treatment_op, "Local Treatment")
      end
    end
  end

  # Strip-only cycle - updated workflow: mask -> jig -> vat inspect -> degrease -> strip -> deox -> rinse -> unjig -> unmask
  def add_strip_only_cycle(sequence, strip_op, treatment_data, treatment_jig_type, masking, aerospace_defense = false)

    # 1. Masking (if configured) - USE PROPER MASKING LIBRARY VALIDATION
    if OperationLibrary::Masking.masking_selected?(masking)
      Rails.logger.info "✅ Masking validation passed - adding masking operations"
      masking_methods = masking["methods"] || {}

      masking_operation = OperationLibrary::Masking.get_masking_operation(masking_methods)
      safe_add_to_sequence(sequence, masking_operation, "Strip Masking")

      masking_inspection = OperationLibrary::Masking.get_masking_inspection_operation
      safe_add_to_sequence(sequence, masking_inspection, "Strip Masking Inspection")
    else
    end

    # 2. Jig - USE TREATMENT-SPECIFIC JIG TYPE
    safe_add_to_sequence(sequence, OperationLibrary::JigUnjig.get_jig_operation(treatment_jig_type), "Strip Jig")

    # 3. VAT Inspection (before degrease)
    safe_add_to_sequence(sequence, OperationLibrary::InspectFinalInspectVatInspect.get_vat_inspection_operation, "VAT Inspection")

    # 4. Degrease + rinse
    degrease = OperationLibrary::DegreaseOperations.get_degrease_operation(aerospace_defense: aerospace_defense)
    safe_add_to_sequence(sequence, degrease, "Strip Degrease")
    safe_add_to_sequence(sequence, get_rinse(degrease, false, masking), "Rinse after Strip Degrease")

    # 5. Strip operation + rinse
    safe_add_to_sequence(sequence, strip_op, "Strip Operation")
    safe_add_to_sequence(sequence, get_rinse(strip_op, false, masking), "Rinse after Strip")

    # 6. DeOx pretreatment + rinse (NEW: Added for proper surface preparation after stripping)
    if defined?(OperationLibrary::Pretreatments)
      deox_op = OperationLibrary::Pretreatments.get_simple_pretreatment_operation(aerospace_defense: aerospace_defense)
      if deox_op
        safe_add_to_sequence(sequence, deox_op, "Strip DeOx")
        safe_add_to_sequence(sequence, get_rinse(deox_op, false, masking), "Rinse after Strip DeOx")
      end
    end

    # 7. Unjig
    safe_add_to_sequence(sequence, OperationLibrary::JigUnjig.get_unjig_operation, "Strip Unjig")

    # 8. Masking removal (if masking was applied) - USE PROPER MASKING LIBRARY LOGIC
    if OperationLibrary::Masking.masking_selected?(masking)
      masking_methods = masking["methods"] || {}

      if OperationLibrary::Masking.masking_removal_required?(masking_methods)
        OperationLibrary::Masking.get_masking_removal_operations.each do |removal_op|
          safe_add_to_sequence(sequence, removal_op, "Strip Masking Removal")
        end
      else
      end
    end
  end

  # ENP cycle - USE TREATMENT-SPECIFIC JIG TYPE
  def add_enp_cycle(sequence, enp_op, treatment_data, treatment_jig_type, aerospace_defense = false)
    # 1. Jig - USE TREATMENT-SPECIFIC JIG TYPE
    safe_add_to_sequence(sequence, OperationLibrary::JigUnjig.get_jig_operation(treatment_jig_type), "ENP Jig")

    # 2. VAT Inspection (before degrease)
    safe_add_to_sequence(sequence, OperationLibrary::InspectFinalInspectVatInspect.get_vat_inspection_operation, "VAT Inspection")

    # 3. Degrease + rinse (ONLY for aluminium-based alloys)
    selected_alloy = get_selected_enp_alloy_for_treatment_data(treatment_data)
    if OperationLibrary::DegreaseOperations.aluminium_based_alloy?(selected_alloy)
      degrease = OperationLibrary::DegreaseOperations.get_degrease_operation(aerospace_defense: aerospace_defense)
      safe_add_to_sequence(sequence, degrease, "ENP Degrease")
      safe_add_to_sequence(sequence, get_rinse(degrease, true, {}), "ENP Rinse after Degrease")
    end

    # 4. ENP pretreatments + rinses
    if defined?(OperationLibrary::Pretreatments)
      if selected_alloy
        pretreatments = OperationLibrary::Pretreatments.get_pretreatment_sequence([enp_op], selected_alloy, aerospace_defense: aerospace_defense)
        pretreatments.each do |pretreat|
          safe_add_to_sequence(sequence, pretreat, "ENP Pretreatment")
          safe_add_to_sequence(sequence, get_rinse(pretreat, true, {}), "ENP Rinse after Pretreatment") unless pretreat.process_type == 'rinse'
        end
      end
    end

    # 5. ENP operation + rinse
    safe_add_to_sequence(sequence, enp_op, "ENP Operation")
    safe_add_to_sequence(sequence, get_rinse(enp_op, true, {}), "ENP Rinse after Operation")

    # 6. Unjig
    safe_add_to_sequence(sequence, OperationLibrary::JigUnjig.get_unjig_operation, "ENP Unjig")
  end

  def needs_degrease?(op, selected_alloy = nil)
    # ENP has conditional degrease based on alloy
    if op.process_type == 'electroless_nickel_plating'
      return OperationLibrary::DegreaseOperations.aluminium_based_alloy?(selected_alloy)
    end

    # Chemical conversion has conditional degrease based on material
    if op.process_type == 'chemical_conversion'
      return !OperationLibrary::DegreaseOperations.magnesium_material?(selected_alloy)
    end

    # All other processes require degrease
    ['standard_anodising', 'hard_anodising', 'chromic_anodising', 'stripping_only'].include?(op.process_type)
  end

  def needs_pretreatment?(op)
    defined?(OperationLibrary::Pretreatments) && ['standard_anodising', 'hard_anodising', 'chromic_anodising', 'chemical_conversion', 'electroless_nickel_plating'].include?(op.process_type)
  end

  def is_anodising?(op)
    ['standard_anodising', 'hard_anodising', 'chromic_anodising'].include?(op.process_type)
  end

  # Dye hash as normalised by get_treatments: enabled flag or a colour present.
  def treatment_dyed?(dye)
    return false unless dye.is_a?(Hash)
    dye["enabled"] == true || dye["enabled"] == "true" || dye["color"].present?
  end

  def get_rinse(op, has_enp, masking = {})
    OperationLibrary::RinseOperations.get_rinse_operation(op, ppi_contains_electroless_nickel: has_enp, masking: masking)
  end

  # Get the appropriate material/alloy for pretreatment sequence
  def get_selected_material_for_pretreatment(op, treatment_data)
    if op.process_type == 'electroless_nickel_plating'
      # ENP uses alloy for pretreatment
      alloy = treatment_data["selected_alloy"] || operation_selection["selected_enp_alloy"]
      convert_alloy_to_pretreatment_format(alloy)
    elsif op.process_type == 'chemical_conversion'
      # Chemical conversion uses material type for pretreatment
      material_type = treatment_data["selected_material_type"]
      convert_material_type_to_pretreatment_format(material_type)
    else
      # Other treatments don't need specific material info for pretreatment
      nil
    end
  end

  def add_enp_strip_mask_ops(sequence)
    return unless defined?(OperationLibrary::EnpStripMask)
    strip_type = operation_selection["enp_strip_type"] || 'nitric'
    sequence.concat(OperationLibrary::EnpStripMask.operations(strip_type))
  end

  # Helper method to get ENP alloy from treatment data
  def get_selected_enp_alloy_for_treatment_data(treatment_data)
    return nil unless treatment_data && treatment_data["selected_alloy"]

    # Convert from form format to pretreatment format
    convert_alloy_to_pretreatment_format(treatment_data["selected_alloy"])
  end

  # Convert form alloy values to pretreatment sequence keys
  def convert_alloy_to_pretreatment_format(form_alloy)
    return nil if form_alloy.blank?

    mapping = {
      'steel' => 'STEEL',
      'stainless_steel' => 'STAINLESS_STEEL',
      '316_stainless_steel' => 'THREE_ONE_SIX_STAINLESS_STEEL',
      'aluminium' => 'ALUMINIUM',
      'copper' => 'COPPER',
      'brass' => 'BRASS',
      '2000_series_alloys' => 'TWO_THOUSAND_SERIES_ALLOYS',
      'stainless_steel_with_oxides' => 'STAINLESS_STEEL_WITH_OXIDES',
      'copper_sans_electrical_contact' => 'COPPER_SANS_ELECTRICAL_CONTACT',
      'cope_rolled_aluminium' => 'COPE_ROLLED_ALUMINIUM',
      'mclaren_sta142_procedure_d' => 'MCLAREN_STA142_PROCEDURE_D'
    }

    mapping[form_alloy]
  end

  # Convert form material type values to pretreatment sequence keys for chemical conversion
  def convert_material_type_to_pretreatment_format(form_material_type)
    return nil if form_material_type.blank?

    mapping = {
      'aerospace_minimal' => 'AEROSPACE_MINIMAL',
      'castings_plate' => 'CASTINGS_PLATE',
      'machined_wrought' => 'MACHINED_WROUGHT',
      'magnesium' => 'MAGNESIUM'
    }

    mapping[form_material_type]
  end

  # Validation and setup
  def validate_treatments
    treatments_data = parse_treatments_data
    errors.add(:base, "cannot select more than 5 treatments") if treatments_data.length > 5

    # Validate that each treatment has a jig type selected
    treatments_data.each_with_index do |treatment, index|
      if treatment["selected_jig_type"].blank?
        errors.add(:base, "treatment #{index + 1} must have a jig type selected")
      end
    end
  end

  def treatments_changed?
    customisation_data_changed? && customisation_data_change&.any? { |before, after|
      parse_treatments_from_data(before) != parse_treatments_from_data(after)
    }
  end

  def parse_treatments_from_data(data)
    return [] unless data&.dig("operation_selection", "treatments")

    treatments = data.dig("operation_selection", "treatments")
    if treatments.is_a?(String)
      JSON.parse(treatments) rescue []
    else
      treatments || []
    end
  end

  def normalize_part_details
    self.part_number = part_number&.upcase&.strip
    self.part_issue = part_issue&.strip  # Preserve customer's preferred case
    self.material = self.class.normalize_material(material)
  end

  # The shop calls an alloy by its designation: "6082", "7075-T6", "2024-T3",
  # "6061-T6 clad". Strip the "Aluminium / Aluminum / Al / AL alloy" wrapping
  # people (and the assistant) put around it. Anything that isn't an alloy
  # designation (steel, brass, "stainless 316") is left alone.
  def self.normalize_material(value)
    return value if value.blank?
    v = value.to_s.strip.gsub(/\s+/, " ")
    if v.match?(/\A(aluminium|aluminum|alu|al)\b/i) && v.match?(/\b[1-8]\d{3}\b|\bLM\d+\b/i)
      v = v.sub(/\A(aluminium|aluminum|alu|al)\.?(\s+alloy)?\s*[-:]?\s*/i, "")
      v = v.sub(/\s+(aluminium|aluminum)(\s+alloy)?\z/i, "")
    end
    v.sub(/\A(?:alloy)\s+(?=[1-8]\d{3})/i, "")
  end

  def set_defaults
    self.enabled = true if enabled.nil?
    self.customisation_data = {} if customisation_data.blank?
    self.part_issue = 'A' if part_issue.blank?
    self.each_price = 0.0 if each_price.nil?
  end

  def disable_replaced_part
    replaces&.disable! if replaces_id.present?
  end

  # Helper method to extract ENP target thickness from treatments data for operation interpolation
  def get_enp_target_thickness_from_treatments(treatments_data)
    enp_treatment = treatments_data.find { |t| t["type"] == "electroless_nickel_plating" && t["target_thickness"] }
    enp_treatment&.dig("target_thickness")&.to_f
  end

  # ── Provenance ───────────────────────────────────────────────────────
  # AI-created parts carry operation_selection.cloned_from (the template's
  # id) and created_by "ai", so a bad part can be traced to its template and
  # its siblings found. Purely informational.
  public

  def ai_clone?
    customisation_data.dig("operation_selection", "cloned_from").present? ||
      customisation_data.dig("operation_selection", "created_by").to_s == "ai"
  end

  # ── 2014 vat rule ────────────────────────────────────────────────────
  #
  # 2014 (also written H15 / HE15 / L168) must never be hard anodised in
  # vats 1, 3, 9 or 12 - vat 2 or vat 5 only. The library's 2014 recipes all
  # obey that, but parts kept arriving in the wrong vats another way: a
  # 6000- or 7000-series recipe picked for a 2014 part, a copied route, or
  # the vat list edited by hand on a locked op. So the rule is checked on
  # the PART, whatever wrote the route - form, route editor, copy, assistant
  # or route check - whenever the route or the material changes. Parts that
  # already break it are not blocked from unrelated saves (a file upload);
  # they are blocked the next time their route or material is touched.
  #
  # Hard anodise ops only: the sacrificial "double anodise" pre-treatment
  # lists every vat by design and is not the coating.
  ALLOY_2014_PATTERN  = /\b2014A?\b|\bHE?\s?15(?:[A-Z]{1,3})?\b|\bL\s?168\b|\bLT\s?68\b/i
  ALLOY_2014_KEYS     = %w[2014 h15 lt68 l168].freeze
  FORBIDDEN_2014_VATS = [1, 3, 9, 12].freeze

  def alloy_2014?
    return true if material.to_s.match?(ALLOY_2014_PATTERN)
    parse_treatments_data.any? { |t| ALLOY_2014_KEYS.include?(t["selected_alloy"].to_s.downcase) }
  end

  # ["op 9 (6000_HARD_25_MULTI) lists vat 1, 3, 9, 12", ...] - empty when
  # the part is not 2014 or obeys the rule. Public so the console can ask:
  #   Part.find(id).forbidden_2014_vat_ops
  def forbidden_2014_vat_ops
    return [] unless alloy_2014?

    locked = customisation_data.dig("operation_selection", "locked_operations")
    ops = if locked.present?
            locked
          else
            # A part fresh off the form has treatments but no locked ops yet.
            get_operations_with_auto_ops.map.with_index(1) do |op, i|
              { "position" => i, "id" => op.id, "process_type" => op.process_type, "operation_text" => op.operation_text,
                "vat_numbers" => (op.respond_to?(:vat_numbers) ? op.vat_numbers : nil),
                "alternates" => (op.respond_to?(:alternates) ? op.alternates : nil) }
            end
          end

    ops.flat_map do |op|
      [op, *Array(op["alternates"])].filter_map do |o|
        next unless o["process_type"].to_s == "hard_anodising" || o["operation_text"].to_s.match?(/\A[\s*]*hard anodis/i)
        in_text = o["operation_text"].to_s[/vats? ([\d,\s]+)/i, 1].to_s.scan(/\d+/).map(&:to_i)
        bad     = (in_text | Array(o["vat_numbers"]).map(&:to_i)) & FORBIDDEN_2014_VATS
        "op #{op['position']} (#{o['id']}) lists vat #{bad.sort.join(', ')}" if bad.any?
      end
    end
  rescue => e
    # A library lookup blowing up must not stop parts being saved.
    Rails.logger.warn "[Part] 2014 vat check skipped for #{part_number}: #{e.message}"
    []
  end

  def route_or_material_changed?
    return true if new_record? || material_changed?
    return false unless customisation_data_changed?
    was = customisation_data_was&.dig("operation_selection") || {}
    now = customisation_data&.dig("operation_selection") || {}
    was["locked_operations"] != now["locked_operations"] || was["treatments"] != now["treatments"]
  end

  def alloy_2014_stays_out_of_forbidden_vats
    forbidden_2014_vat_ops.each do |problem|
      errors.add(:base, "2014 (H15 / L168) must not be hard anodised in vats 1, 3, 9 or 12 — #{problem}. " \
                        "Use a 2014 recipe in vat 2 or vat 5.")
    end
  end

  # ── Library conformance ──────────────────────────────────────────────
  #
  # Route cards are built from the operation library; nobody gets to type
  # their own process text onto a new part. The form can't (it generates ops
  # from the library), but the AI assistant writes locked_operations directly
  # when it clones a template, and has been known to "improve" the text.
  # On create, every locked op whose id the library knows must carry the
  # library's text (aerospace variant included), and every sealing op must
  # be one of the real sealing operations. Ids the library can't resolve
  # (dye / masking / per-jig families aren't enumerable here) are let
  # through unchecked — that's a gap, not a licence.
  #
  # Public so the console (and the assistant, after creating) can ask a part
  # what it would fail on: Part.find(id).library_text_deviations
  public

  def library_text_deviations
    ops = customisation_data.dig("operation_selection", "locked_operations") || []
    return [] if ops.empty?
    library = library_operations_by_id
    sealing_ids = OperationLibrary::Sealing.available_sealing_types.map { |t| t[:value] }

    # Copies: context-dependent ops (jig, stripping...) can't match the
    # context-free library lookup, so the source part's text is also accepted.
    source_texts = Array(copied_from&.get_operations_with_auto_ops)
                     .group_by { |o| o.id.to_s }
                     .transform_values { |v| v.map { |o| squash(o.operation_text) } }

    ops.filter_map do |op|
      id   = op["id"].to_s
      text = op["operation_text"].to_s
      if op["process_type"].to_s == "sealing" && !sealing_ids.include?(id)
        "op #{op['position']} (#{id}): not a library sealing operation — use one of #{sealing_ids.join(', ')}"
      elsif (lib = library[id]) && squash(lib.operation_text) != squash(text) &&
            !Array(source_texts[id]).include?(squash(text))
        "op #{op['position']} (#{id}): text differs from the library — use exactly Operation.all_operations.find { |o| o.id == \"#{id}\" }.operation_text"
      end
    end
  end

  private

  def locked_operations_conform_to_library
    library_text_deviations.each { |msg| errors.add(:base, msg) }
  rescue => e
    # A library lookup blowing up must not stop parts being created.
    Rails.logger.warn "[Part] library conformance check skipped for #{part_number}: #{e.message}"
  end

  def library_operations_by_id
    ad   = aerospace_defense?
    list = []
    list.concat(Operation.all_operations(nil, ad)) rescue nil
    list.concat(fixed_support_operations) rescue nil
    list.concat(OperationLibrary::Sealing.operations(aerospace_defense: ad)) rescue nil
    list.compact.index_by { |o| o.id.to_s }
  end

  def squash(text) = text.to_s.gsub(/\s+/, " ").strip

  def validate_locked_operations_integrity
    return true unless locked_for_editing?

    locked_ops = customisation_data.dig('operation_selection', 'locked_operations') || []
    return true if locked_ops.empty?

    positions = locked_ops.map { |op| op["position"].to_i }.sort
    expected_positions = (1..positions.length).to_a

    if positions != expected_positions
      renumber_operations
    end

    true
  end
end
