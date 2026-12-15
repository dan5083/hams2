# app/models/works_order.rb - Fixed pricing calculation and operations handling + counter cache updates
class WorksOrder < ApplicationRecord
  include CustomerOrderCounterCache

  # Upper bound on batches per works order. The practical driver is the process
  # record UI, which renders one batch at a time - this is a sanity ceiling on
  # derived batch counts (e.g. 1 part per batch on a 3,000 part order), not a
  # process limit.
  MAX_BATCHES = 120

  # Customer reference prints on the certificate of conformity. It was 100
  # characters (room for a Lufthansa CS-Order / serial); raised so a
  # consolidated booking can carry the customer's own part numbers and
  # quantities there (Hydro Group titanium: one works order, many part
  # numbers). PurchaseOrderService truncates to this when booking.
  CUSTOMER_REFERENCE_MAX = 500

  belongs_to :customer_order
  belongs_to :part
  belongs_to :issued_by, class_name: 'User', optional: true
  belongs_to :process_group, optional: true

  has_many :release_notes, dependent: :restrict_with_error
  has_many :promises, dependent: :destroy
  has_one :customer, through: :customer_order

  store_accessor :additional_charge_data, :selected_charge_ids, :custom_amounts

  validates :number, presence: true, uniqueness: true
  validates :part_number, presence: true
  validates :part_issue, presence: true
  validates :part_description, presence: true
  validates :quantity, presence: true, numericality: { greater_than: 0 }
  validates :quantity_released, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :lot_price, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :price_type, inclusion: { in: ['lot', 'each'] }
  validates :each_price, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :customer_reference, length: { maximum: CUSTOMER_REFERENCE_MAX }, allow_blank: true

  validate :validate_quantity_released
  validate :validate_each_price_when_required

  scope :active, -> { where(voided: false) }
  scope :voided, -> { where(voided: true) }
  scope :open, -> { where(is_open: true, voided: false) }
  scope :closed, -> { where(is_open: false, voided: false) }
  scope :with_unreleased_quantity, -> { where('quantity > quantity_released AND voided = false') }

  before_validation :calculate_lot_price_from_each_price, if: :should_calculate_lot_price?
  before_validation :set_part_details, if: :part_changed?
  before_validation :set_works_order_number, if: :new_record?
  before_validation :set_part_details_from_relationship, if: :should_sync_part_details?
  before_validation :normalise_additional_charges, if: :will_save_change_to_additional_charge_data?
  after_initialize :set_defaults, if: :new_record?
  after_update :update_open_status
  after_create :update_part_pricing, if: :should_update_part_pricing_on_create?
  after_update :update_part_pricing, if: :should_update_part_pricing?

  # A grouped WO cannot quietly disappear: pre-freeze this is bookkeeping,
  # post-freeze remove_works_order! raises and blocks the destroy.
  before_destroy :leave_process_group, if: :grouped?

  # On booking in, look for an open sibling on the SAME customer order whose
  # part hashes to the identical route, and batch with it automatically -
  # either joining the sibling's existing (unfrozen) group or forming a fresh
  # one. Deliberately scoped to the customer order, not the customer:
  # same-route WOs on different POs may well run as one bar, but batching
  # them is a decision, not a default. Failure here must never block booking
  # a works order in - it logs and moves on; the checkboxes remain.
  after_create :auto_group_with_siblings

  # NEW: Counter cache callbacks
  after_save :update_is_fully_released_flag
  after_save :update_customer_order_counts, if: :saved_change_to_quantity_released_or_voided_or_is_open?

  # Navbar contract-review badge (ShopSectionBoard.pending_contract_review_count)
  # is cached; any WO commit can change it (new WO, review signed via
  # customised_process_data, void, close, release), so bust unconditionally -
  # a cache delete is far cheaper than being clever about which change matters.
  after_commit :expire_contract_review_count
  after_destroy :update_customer_order_counts

  def display_name
    "WO#{number}"
  end

  def customer_name
    customer_order.customer.name
  end

  def unreleased_quantity
    [quantity - quantity_released, 0].max
  end

  def quantity_remaining
    unreleased_quantity
  end

  def fully_released?
    quantity_released >= quantity
  end

  def manufacturing_complete?
    fully_released?
  end

  def can_be_released?
    !voided && !fully_released?
  end

  def can_be_voided?
    return false if grouped? && !process_group.can_remove?(self)
    release_notes.empty?
  end

  def void!
    return false unless can_be_voided?
    # Leaving the group is allowed until processing starts (the lead's
    # manifest is rewritten). Once processed, or if this WO is the lead
    # holding the signed record, can_be_voided? already said no.
    process_group.remove_works_order!(self) if grouped?
    update!(voided: true, is_open: false)
  end

  # ==========================================================================
  # PROCESS GROUPS - one shared process record across several works orders
  # whose parts run the identical route (same ops text, same OCV specs), so
  # one tank load = one sign-off session. The record physically lives on the
  # group's LEAD works order in customised_process_data, exactly as a solo
  # WO's record does - the engine below runs unchanged; only quantity and
  # open/closed semantics widen to the whole group. Members carry no record
  # of their own: their pages link to the lead.
  # ==========================================================================

  def grouped?
    process_group_id.present?
  end

  # The lead holds the record. First member by WO number at creation;
  # reassigned only pre-freeze.
  def process_lead?
    grouped? && process_group.lead_works_order_id == id
  end

  def grouped_member?
    grouped? && !process_lead?
  end

  def process_record_owner
    grouped? ? process_group.lead_works_order : self
  end

  # What batch validations measure against: a lead answers for the whole
  # tank load, everything else for itself.
  def record_quantity
    process_lead? ? process_group.total_quantity : quantity.to_i
  end

  def unvoid!
    return false unless voided
    update!(voided: false, is_open: true)
  end

  def total_lot_price
    lot_price
  end

  def total_each_price
    return 0 unless each_price.present? && price_type == 'each'
    quantity * each_price
  end

  def total_price
    case price_type
    when 'lot'
      total_lot_price
    when 'each'
      total_each_price
    else
      0
    end
  end

  def price_per_unit
    return lot_price / quantity if price_type == 'lot' && quantity > 0
    return each_price if price_type == 'each' && each_price.present?
    0
  end

  # FIXED: Get specification from part's specification field
  def specification
    part&.specification.presence || ""
  end

  def material
    part&.material.presence || ""
  end

  def specified_thicknesses
    part&.specified_thicknesses.presence || ""
  end

  # The part's standing instructions plus anything that came with this order
  # (booking_notes: PO instructions, the unpriced warning). Shown in the
  # yellow box on the show page and on the route card. Kept OFF the frozen
  # process record so writing it never freezes the WO.
  def special_instructions
    [part&.special_instructions, booking_notes].map(&:presence).compact.join("\n\n").presence
  end

  def process_type
    part&.process_type
  end

  def aerospace_defense?
    part&.aerospace_defense? || false
  end

  # FIXED: Get operations from part for route cards
  def operations_with_auto_ops
    return [] unless part

    part.get_operations_with_auto_ops
  rescue => e
    Rails.logger.error "Error getting operations for WO#{number}: #{e.message}"
    []
  end

  # ============================================================================
  # PAPERLESS PROCESS RECORD (frozen operations, batches, sign-offs, OCV)
  # ============================================================================
  #
  # The WO's process record lives in customised_process_data:
  #   "batch_count" - how many batches this WO runs (operator-set, default 1)
  #   "batches"     - [{"number" => 1, "date" => "2026-07-27"}] date set at
  #                   that batch's first sign-off
  #   "operations"  - frozen snapshot; per op:
  #       "sign_offs"    => { "1" => {"id","name"}, ... }  (keyed by batch)
  #       "ocv_readings" => { "1" => {field => value}, ... } (keyed by batch)
  #                         A field listed in the spec's "options" hash (e.g.
  #                         "vat_used" => ["1","3","9","12"] on a multi-vat
  #                         hard anodise) is a CHOICE: drawn as a select,
  #                         required before sign-off, and only ever one of
  #                         the listed values - see assert_option_values!
  #       "alternates"   => [ {text, ocv, vat_numbers, ...}, ... ] other ways
  #                         this step may be run (e.g. the same hard anodise
  #                         in a different vat) - frozen with the primary
  #       "alternate_choices" => { "1" => 0, "2" => 1, ... } which of
  #                         [primary, *alternates] each batch actually ran
  #                         (0 = primary); stamped at sign-off, locked by it
  #
  # Until the first write, operations render live from the part (pre-work
  # corrections flow through). The first write freezes the full snapshot -
  # verbatim text plus OCV specs - and everything happens against the frozen
  # copy from then on. The part can change; this WO's record cannot.

  def frozen_operations
    ops = customised_process_data&.dig("operations")
    ops.present? ? ops : nil
  end

  # Once an operation carries sign-offs, its text, OCV spec, existing
  # sign-offs, recorded readings, and batch dates are immutable through every
  # ActiveRecord path - console sessions and AI tooling included. New records
  # may be added via the mutators; history cannot be rewritten.
  before_save :protect_frozen_process_record, if: :customised_process_data_changed?

  # Discarding a process record is the digital equivalent of binning a route
  # card and reprinting it: allowed only while nothing has been released
  # against it, so nothing here has left the building. The superseded record
  # is NOT kept - pre-release it's a draft, not a record.
  #
  # What is kept is a one-line breadcrumb per discard. Not for auditors: for
  # you. A works order discarded once was a typo; discarded four times means
  # the part setup is wrong and every WO for it will do the same thing.
  # Sets the flag the immutability guard yields to; nothing else may.
  def discard_process_record!(user, reason = nil)
    if grouped_member?
      raise "This works order's process record is held on WO#{process_record_owner.number} (#{process_group.display_name})"
    end
    raise "Nothing to discard - this works order has no frozen process record" unless operations_frozen?
    if process_lead?
      unless process_group.works_orders.all? { |wo| wo.release_notes.empty? }
        raise "#{process_group.display_name} has release notes; its process record cannot be discarded"
      end
      raise "#{process_group.display_name} is complete; its record is read-only" unless process_group.record_open?
    else
      raise "This works order has release notes; its process record cannot be discarded" unless release_notes.empty?
      raise "This works order is closed" unless is_open
    end

    data = customised_process_data || {}
    entry = { "at" => Time.current.iso8601, "by" => user.display_name }
    entry["reason"] = reason.to_s.strip if reason.present?

    # Batch structure is a property of THIS works order, not of the part, so it
    # survives - only the part-derived snapshot and everything recorded against
    # it goes. Batch dates were stamped at sign-off, so they go with it.
    self.customised_process_data = {
      "discards" => (data["discards"] || []) + [entry],
      "batch_count" => data["batch_count"],
      "parts_per_batch" => data["parts_per_batch"],
      "batches" => (data["batches"] || []).map { |b| b.slice("number", "qty") },
      "forks" => data["forks"].presence&.map { |f|
        f.slice("from_position", "parts_per_batch", "batch_count")
         .merge("batches" => (f["batches"] || []).map { |b| b.slice("number", "qty") })
      }
    }.compact

    @discarding_process_record = true
    save!
  ensure
    @discarding_process_record = false
  end

  def discards
    customised_process_data&.dig("discards") || []
  end

  def can_discard_process_record?
    return false if grouped_member?
    if process_lead?
      operations_frozen? && process_group.record_open? &&
        process_group.works_orders.all? { |wo| wo.release_notes.empty? }
    else
      operations_frozen? && is_open && release_notes.empty?
    end
  end

  def protect_frozen_process_record
    return if @discarding_process_record
    return if @undoing_sign_off # undo_sign_off! makes exactly one change and logs it
    return if @deleting_batch   # delete_batch! renumbers keys above the deleted batch and logs it

    old_ops = customised_process_data_was&.dig("operations")
    return if old_ops.blank?
    new_ops = customised_process_data&.dig("operations") || []

    old_ops.each do |old_op|
      pos = old_op["position"]
      signed = old_op["sign_offs"].presence || {}
      readings = old_op["ocv_readings"].presence || {}
      next if signed.empty? && readings.empty?

      new_op = new_ops.find { |o| o["position"] == pos }
      if new_op.nil?
        errors.add(:base, "Operation #{pos} has process records and cannot be removed")
        throw :abort
      end

      if signed.any? && (new_op["operation_text"] != old_op["operation_text"] || new_op["ocv"] != old_op["ocv"] || new_op["alternates"] != old_op["alternates"])
        errors.add(:base, "Operation #{pos} has signed batches; its text, OCV spec and alternates are immutable")
        throw :abort
      end

      signed.each do |batch, so|
        unless new_op.dig("sign_offs", batch) == so
          errors.add(:base, "Operation #{pos} batch #{batch}: sign-offs cannot be altered or removed")
          throw :abort
        end

        # The sign-off certifies WHICH route the batch ran as much as the
        # readings it took on it.
        unless new_op.dig("alternate_choices", batch) == old_op.dig("alternate_choices", batch)
          errors.add(:base, "Operation #{pos} batch #{batch}: the chosen route is locked by sign-off")
          throw :abort
        end

        # A sign-off certifies the readings that were on screen when it was
        # made. Those readings are part of the record from that moment.
        old_row = readings[batch]
        next if old_row.blank?
        unless new_op.dig("ocv_readings", batch) == old_row
          errors.add(:base, "Operation #{pos} batch #{batch}: readings are locked by sign-off")
          throw :abort
        end
      end
    end

    # Notes and sign-off undo breadcrumbs are append-only annotations: once
    # written, part of the record regardless of whether the operation is
    # signed. New entries may be appended; existing ones can never be edited,
    # reordered or removed - a wrong note is corrected by a later note,
    # exactly like an initialled annotation on a paper card.
    old_ops.each do |old_op|
      %w[notes sign_off_undos].each do |field|
        old_entries = old_op[field].presence
        next if old_entries.blank?

        new_op = new_ops.find { |o| o["position"] == old_op["position"] }
        unless new_op && (new_op[field] || []).first(old_entries.length) == old_entries
          errors.add(:base, "Operation #{old_op['position']}: #{field == 'notes' ? 'notes' : 'sign-off undo records'} are append-only and cannot be altered or removed")
          throw :abort
        end
      end
    end

    # Batch numbers carrying any sign-off, across all operations.
    signed_batches = old_ops.flat_map { |o| (o["sign_offs"] || {}).keys }
                            .reject { |k| k == "wo" }.map(&:to_i).uniq

    (customised_process_data_was&.dig("batches") || []).each do |old_b|
      new_b = (customised_process_data&.dig("batches") || []).find { |b| b["number"] == old_b["number"] }

      if old_b["date"].present? && !(new_b && new_b["date"] == old_b["date"])
        errors.add(:base, "Batch #{old_b['number']} is dated; batch dates cannot be altered or removed")
        throw :abort
      end

      # Sign-off validates against the batch quantity, so re-batching must not
      # rewrite the quantity of a batch that has already been signed for.
      if signed_batches.include?(old_b["number"].to_i) && old_b["qty"].present? &&
         !(new_b && new_b["qty"] == old_b["qty"]) && !@correcting_batch_qty
        errors.add(:base, "Batch #{old_b['number']} is signed off at qty #{old_b['qty']}; its quantity cannot be changed")
        throw :abort
      end
    end
  end

  def operations_frozen?
    frozen_operations.present?
  end

  # The record shows the parts have physically entered the process: a sign-off
  # or OCV reading against a BATCH (not a WO-scoped op like contract review or
  # incoming inspection, which precede loading), or a batch date stamped in
  # any section. This, not the snapshot's existence, is what locks a process
  # group's membership - see ProcessGroup#membership_locked?.
  def processing_started?
    ops = frozen_operations
    return false if ops.blank?
    return true if ops.any? { |o|
      ((o["sign_offs"] || {}).keys + (o["ocv_readings"] || {}).keys).any? { |k| k != "wo" }
    }
    sections.any? { |sec| section_batches(sec).any? { |b| b["date"].present? } }
  end

  # Pilot gate. Whether a route has a digital process record at all is a
  # property of the PART, not of this works order - see Part#paperless? for
  # the process families in and out. What lives here is the works-order half:
  # when a paperless part's record is live.
  #
  # A frozen record is viewable FOREVER - closing (or voiding) a works order
  # must never hide its completed process record. Mutation is a separate
  # question: every record mutator calls assert_record_open!, so a closed
  # WO's record is read-only.
  #
  # For never-frozen WOs, ones with nothing left to release predate the
  # paperless rollout (or are effectively finished) and complete on their
  # printed paper record - only jobs with parts still to process get the
  # live record.
  def paperless_record?
    # A member's record IS the lead's - its own page renders no record UI,
    # just a link to the lead (the view gates every record card on this).
    return false if grouped_member?
    return true if operations_frozen?
    if process_lead?
      return false unless process_group.record_open?
      return false unless process_group.unreleased_quantity > 0
    else
      return false unless is_open
      return false unless unreleased_quantity > 0
    end
    part.present? && part.paperless?
  end

  # Same gate as #paperless_record?, for a loaded collection. Memoises the part
  # lookup so a list page doesn't run get_operations_with_auto_ops per row.
  def self.paperless_ids(works_orders)
    by_part = {}
    works_orders.select { |wo|
      # Grouped WOs are rare; take the slow path so lead/member semantics hold.
      next wo.paperless_record? if wo.process_group_id.present?
      next true  if wo.operations_frozen?
      next false unless wo.is_open
      next false unless wo.unreleased_quantity > 0
      next false if wo.part_id.blank?
      next false if wo.part.blank?

      by_part.fetch(wo.part_id) { by_part[wo.part_id] = wo.part.paperless? }
    }.map(&:id).to_set
  end

  def process_batch_count
    (customised_process_data&.dig("batch_count") || 1).to_i.clamp(1, MAX_BATCHES)
  end

  # Set when the batch structure was derived from a parts-per-batch figure;
  # nil when the count was set by hand. Drives the redisplayed input only -
  # "batches" remains the record.
  def parts_per_batch
    customised_process_data&.dig("parts_per_batch")
  end

  # Naive derivation for a fork's initial structure (add_fork!): batches
  # 1..n-1 take the full load, the last takes the remainder. The base
  # section is no longer derived at all - it is built one batch at a time
  # with add_batch! and quantities set per batch. (The old "runt" rule that
  # rebalanced a short final load across the last two batches is gone; it
  # was never how the shop actually loaded, and the per-batch qty is
  # editable anyway.)
  def derive_batch_quantities(per_batch, total = record_quantity)
    per_batch = per_batch.to_i
    total = total.to_i
    return {} if per_batch < 1 || total < 1
    count = (total.to_f / per_batch).ceil
    (1..count).index_with { |n| n < count ? per_batch : total - (per_batch * (count - 1)) }
  end

  # ==========================================================================
  # Batch forking. A works order's parts can be regrouped part-way down the
  # process: 48 x 1 through anodising, then 6 x 8 through a later cycle. Each
  # regroup point is a FORK in customised_process_data["forks"]:
  #   { "from_position" => 14, "parts_per_batch" => 8, "batch_count" => 6,
  #     "batches" => [{ "number" => 1, "qty" => "8", "date" => ... }, ...] }
  # The stretch of operations from one fork (or the top of the card) to the
  # next is a SECTION. The base section is the WO's original top-level
  # batch_count / parts_per_batch / batches keys - no forks means exactly the
  # pre-fork behaviour, and no migration is needed.
  # Per-op sign_offs / ocv_readings are keyed by batch number WITHIN the op's
  # own section, so "3" on an anodising op and "3" on a later ENP op are
  # different physical loads and never collide - each op already stores its
  # own keys.
  # ==========================================================================

  def forks
    customised_process_data&.dig("forks") || []
  end

  # Ordered sections. Each is a plain hash:
  #   "key"  - "base" or the fork's from_position as a string; stable identity
  #            for params and the UI
  #   "from" - first operation position the section covers
  #   "data" - the hash holding batch_count / parts_per_batch / batches
  #            (customised_process_data itself for the base section)
  def sections
    base = { "key" => "base", "from" => 1, "data" => (customised_process_data || {}) }
    [base] + forks.sort_by { |f| f["from_position"].to_i }.map do |f|
      { "key" => f["from_position"].to_s, "from" => f["from_position"].to_i, "data" => f }
    end
  end

  def find_section!(key)
    key = key.presence || "base"
    sections.find { |s| s["key"] == key.to_s } ||
      raise("No batch section #{key} on WO#{number}")
  end

  def section_for_position(position)
    sections.reverse.find { |s| s["from"] <= position.to_i } || sections.first
  end

  def section_for_op(op)
    section_for_position(op["position"])
  end

  def section_batch_count(section)
    (section["data"]["batch_count"] || 1).to_i.clamp(1, MAX_BATCHES)
  end

  def section_parts_per_batch(section)
    section["data"]["parts_per_batch"]
  end

  def section_batches(section)
    section["data"]["batches"] || []
  end

  def section_batch_qty(section, batch_number)
    section_batches(section).find { |b| b["number"] == batch_number.to_i }&.dig("qty")
  end

  def section_batch_date(section, batch_number)
    section_batches(section).find { |b| b["number"] == batch_number.to_i }&.dig("date")
  end

  # How many of each member's parts are on this batch - only ever set on a
  # process group lead: { "WO1234" => 40, "WO1235" => 20 }, summing to the
  # batch qty. nil means the batch is UNSPLIT: the load is recorded as a
  # single figure and certifies the bar as a whole (pooled headroom, see
  # #own_signed_off_quantity). Every batch recorded before shares existed is
  # unsplit; so is any batch the operator leaves blank.
  def section_batch_shares(section, batch_number)
    raw = section_batches(section).find { |b| b["number"] == batch_number.to_i }&.dig("shares")
    return nil unless raw.is_a?(Hash)
    shares = raw.transform_values(&:to_i).reject { |_, q| q <= 0 }
    shares.empty? ? nil : shares
  end

  # Which works orders' parts are on this batch, by display name. Derived from
  # the shares when the batch is split; falls back to the legacy "wos" tick
  # list for batches recorded before shares existed. Empty means "every
  # member of the bar". Consumers (thickness_member_labels) want names only.
  def section_batch_wos(section, batch_number)
    shares = section_batch_shares(section, batch_number)
    return shares.keys if shares
    Array(section_batches(section).find { |b| b["number"] == batch_number.to_i }&.dig("wos")).reject(&:blank?)
  end

  # Operation positions a section covers: from its fork point up to the next
  # fork (exclusive), or the end of the card.
  def section_position_range(section)
    secs = sections
    idx = secs.index { |s| s["key"] == section["key"] } || 0
    upper = secs[idx + 1] ? secs[idx + 1]["from"] - 1 : Float::INFINITY
    (section["from"]..upper)
  end

  # Batch-scoped operations belonging to a section.
  def section_ops(section)
    range = section_position_range(section)
    (operations_for_display || []).select do |o|
      range.cover?(o["position"].to_i) && !wo_scoped_operation?(o)
    end
  end

  def section_signed_batch_numbers(section)
    section_ops(section).flat_map { |o| (o["sign_offs"] || {}).keys }
                        .reject { |k| k == "wo" }.map(&:to_i).uniq.sort
  end

  def section_batch_statuses(section)
    ops = section_ops(section)
    (1..section_batch_count(section)).index_with do |n|
      key = n.to_s
      signed = ops.count { |o| (o["sign_offs"] || {})[key].present? }
      if ops.any? && signed == ops.length
        :complete
      elsif signed > 0 || ops.any? { |o| (o["ocv_readings"] || {})[key].present? }
        :in_progress
      else
        :not_started
      end
    end
  end

  def section_first_incomplete_batch(section)
    section_batch_statuses(section).find { |_n, s| s != :complete }&.first ||
      section_batch_count(section)
  end

  # Highest batch number in this section carrying any record (sign-off,
  # reading, or stamped date) - the section cannot be restructured below it.
  def section_highest_recorded_batch(section)
    numbers = section_ops(section)
              .flat_map { |o| (o["sign_offs"] || {}).keys + (o["ocv_readings"] || {}).keys }
              .reject { |k| k == "wo" }.map(&:to_i)
    numbers += section_batches(section).select { |b| b["date"].present? }.map { |b| b["number"].to_i }
    numbers.max || 0
  end

  def section_batched_quantity_total(section)
    (1..section_batch_count(section)).sum { |n| section_batch_qty(section, n).to_i }
  end

  # Add a fork: from this operation onward the parts run in a new batch
  # structure derived from per_batch (derive_batch_quantities). Refused while any operation in the affected stretch carries
  # a record - a fork renumbers the batches those records were keyed against.
  def add_fork!(from_position, per_batch)
    assert_record_open!
    from = from_position.to_i
    per_batch = per_batch.to_i
    # Validate against the display ops BEFORE any write: a rejected fork must
    # leave the works order exactly as it found it - in particular it must not
    # freeze the record (a save can have side effects, e.g. a fully-released
    # WO closes itself on its next save).
    ops = operations_for_display

    raise "Choose the operation to fork at" if from < 1
    raise "Parts per batch must be at least 1" if per_batch < 1
    raise "Parts per batch cannot exceed the order quantity (#{record_quantity})" if per_batch > record_quantity

    target = ops.find { |o| o["position"] == from }
    raise "No operation at position #{from}" unless target
    raise "Cannot fork at operation #{from}: it certifies the whole works order, not a batch" if wo_scoped_operation?(target)
    raise "A fork already starts at operation #{from}" if forks.any? { |f| f["from_position"].to_i == from }

    first_batchable = ops.reject { |o| wo_scoped_operation?(o) }.map { |o| o["position"].to_i }.min
    if first_batchable.nil? || from <= first_batchable
      raise "Cannot fork at operation #{from} - that is what the works order's own batching is for"
    end

    next_from = forks.map { |f| f["from_position"].to_i }.select { |p| p > from }.min
    affected = ops.select do |o|
      pos = o["position"].to_i
      pos >= from && (next_from.nil? || pos < next_from) && !wo_scoped_operation?(o)
    end
    recorded = affected.select { |o| (o["sign_offs"] || {}).any? || (o["ocv_readings"] || {}).any? }
                       .map { |o| o["position"] }
    if recorded.any?
      raise "Operation #{recorded.join(', ')} already carries records; a fork at op #{from} " \
            "would renumber the batches they were recorded against"
    end

    derived = derive_batch_quantities(per_batch)
    count = derived.length
    raise "#{per_batch} per batch on #{record_quantity} parts gives #{count} batches (max #{MAX_BATCHES})" if count > MAX_BATCHES

    fork = {
      "from_position" => from,
      "parts_per_batch" => per_batch,
      "batch_count" => count,
      "batches" => derived.map { |n, q| { "number" => n, "qty" => q.to_s } }
    }
    freeze_operations!
    customised_process_data["forks"] = (forks + [fork]).sort_by { |f| f["from_position"].to_i }
    customised_process_data_will_change!
    save!
    fork
  end

  # Remove a fork; its operations fall back into the preceding section.
  # Refused once anything in the fork's stretch carries a record.
  def remove_fork!(from_position)
    assert_record_open!
    from = from_position.to_i
    raise "No fork at operation #{from}" unless forks.any? { |f| f["from_position"].to_i == from }

    section = find_section!(from.to_s)
    if section_highest_recorded_batch(section) > 0
      raise "This fork's operations already carry records; it cannot be removed"
    end

    remaining = forks.reject { |f| f["from_position"].to_i == from }
    remaining.empty? ? customised_process_data.delete("forks") : customised_process_data["forks"] = remaining
    customised_process_data_will_change!
    save!
  end

  # Batch numbers carrying a sign-off on any operation.
  def signed_batch_numbers
    section_signed_batch_numbers(sections.first)
  end

  # :complete when every batch-scoped operation is signed for that batch,
  # :in_progress once anything is recorded against it, :not_started otherwise.
  def batch_statuses
    section_batch_statuses(sections.first)
  end

  # Lowest batch that still has work outstanding - the sensible landing batch
  # when the page is opened without an explicit one.
  def first_incomplete_batch
    section_first_incomplete_batch(sections.first)
  end

  # Next operation in THIS batch still needing a sign-off, searching forward
  # from `after` and wrapping. nil when the batch has no outstanding work.
  # WO-scoped operations are skipped - they certify the order, not a batch.
  def next_unsigned_operation_in(batch, after: 0, section: nil)
    section ||= sections.first
    key = batch.to_i.to_s
    positions = section_ops(section)
                  .select { |o| (o["sign_offs"] || {})[key].blank? }
                  .map { |o| o["position"].to_i }
                  .sort

    positions.find { |p| p > after.to_i } || positions.first
  end

  def signed_count_for(op)
    keys = sign_off_keys_for(op)
    (op["sign_offs"] || {}).count { |k, v| keys.include?(k) && v.present? }
  end

  # Whole-record progress in sign-off units: a batch-scoped op contributes
  # one per batch in ITS section, a WO-scoped op contributes one. Resolved
  # through the record owner, so a grouped member reports the lead's bar.
  # partial = readings entered, sign-off pending. next_op = the first op
  # with something left to sign, for "where is it" at a glance.
  #   { total:, signed:, partial:, remaining:, next_op: "Hard anodise…" | nil }
  def sign_off_progress
    owner = process_record_owner
    ops   = owner.operations_for_display || []
    total = signed = partial = 0
    next_op = nil
    ops.each do |o|
      keys = owner.sign_off_keys_for(o)
      done = owner.signed_count_for(o)
      pend = (o["ocv_readings"] || {}).count { |k, v| keys.include?(k) && v.present? && (o["sign_offs"] || {})[k].blank? }
      total += keys.length; signed += done; partial += pend
      next_op ||= o["operation_text"].to_s.gsub(/\*+/, "").strip.truncate(40) if done < keys.length
    end
    { total: total, signed: signed, partial: partial, remaining: total - signed - partial, next_op: next_op }
  end

  def process_batches
    customised_process_data&.dig("batches") || []
  end

  def process_batch_date(batch_number)
    process_batches.find { |b| b["number"] == batch_number.to_i }&.dig("date")
  end

  def process_batch_qty(batch_number)
    process_batches.find { |b| b["number"] == batch_number.to_i }&.dig("qty")
  end

  # qtys: { "1" => "20", "2" => "13" } - parts per batch, recorded like the
  # route card's Qty column. Editable; the sign-offs are the immutable record.
  # section_key: "base" or a fork's from_position. This is the escape hatch
  # that lets a fork GROW after its first batch is signed - the everyday case
  # being "fork at 1 x N, correct B1 to what actually fit on the rack, sign it,
  # then need B2, B3...". Without a section-aware count that WO was stranded:
  # add_fork! sets the count once and remove_fork! refuses once records exist.
  def set_batch_count!(count, qtys = {}, section_key: "base")
    assert_record_open!
    count = count.to_i
    raise "Batch count must be between 1 and #{MAX_BATCHES}" unless (1..MAX_BATCHES).cover?(count)

    highest_used = section_highest_recorded_batch(find_section!(section_key))
    raise "Batch #{highest_used} already has records; cannot reduce below it" if count < highest_used

    freeze_operations!
    data = find_section!(section_key)["data"] # re-resolve after freeze
    data["batch_count"] = count
    # A hand-set count no longer follows from a parts-per-batch figure.
    data.delete("parts_per_batch")
    batches = data["batches"] ||= []
    (qtys || {}).each do |number, qty|
      n = number.to_i
      next unless (1..count).cover?(n)
      entry = batches.find { |b| b["number"] == n } || (batches << { "number" => n }).last
      qty.to_s.strip.empty? ? entry.delete("qty") : entry["qty"] = qty.to_s.strip
    end
    customised_process_data_will_change!
    save!
  end

  # Append ONE batch to a section, leaving every existing batch exactly as it
  # is. This is the everyday way a record grows: how many loads a job takes
  # is only known once the earlier loads have been signed at whatever fitted
  # on the rack, so "set the count up front" is unanswerable. Optional qty
  # for the new batch. Drops parts_per_batch - the structure is hand-built
  # from here. Returns the new batch number.
  def add_batch!(section_key: "base", qty: nil)
    section = find_section!(section_key)
    n = section_batch_count(section) + 1
    raise "#{display_name} already has #{MAX_BATCHES} batches in this section" if n > MAX_BATCHES
    set_batch_count!(n, { n.to_s => qty }, section_key: section_key)
    n
  end

  # Save the whole batch plan for a section in one go - the "Batch plan"
  # dialog. rows is keyed by the row's position in the plan (1..n) and each
  # row carries:
  #   "orig"   - the batch number it had before the edit, blank for a new row
  #   "qty"    - parts on it (blank clears; a lead derives it from the split)
  #   "shares" - (group lead) { "WO1234" => "6", ... }
  # Rows whose "orig" is missing from the plan are deleted - highest first,
  # since delete_batch! closes the gap by renumbering - then the survivors
  # are renumbered in plan order and their quantities applied. Everything
  # goes through the existing primitives, so every guard they carry (records
  # block deletion, signed quantities are logged, the split must sum) holds
  # here without restating it. One transaction: a plan is saved or it isn't.
  def save_batch_plan!(rows, section_key: "base", user: nil)
    assert_record_open!
    rows = (rows || {}).to_h.map { |k, v| [k.to_i, (v || {}).to_h.transform_keys(&:to_s)] }
                           .select { |k, _| k.positive? }.sort_by(&:first)
    raise "A batch plan needs at least one batch" if rows.empty?
    raise "A batch plan can have at most #{MAX_BATCHES} batches" if rows.length > MAX_BATCHES

    transaction do
      section = find_section!(section_key)
      current = (1..section_batch_count(section)).to_a
      kept    = rows.map { |_, r| r["orig"].to_i }.select(&:positive?)
      dups    = kept.tally.select { |_, c| c > 1 }.keys
      raise "Batch #{dups.first} appears twice in the plan" if dups.any?
      raise "Batch #{(kept - current).first} is not on this record" if (kept - current).any?

      (current - kept).sort.reverse.each { |n| delete_batch!(n, section_key: section_key, user: user) }

      # Survivors keep their relative order, so after the gap-closing deletes
      # plan row i IS batch i for every kept row. New rows can only follow.
      kept_sorted = kept.sort
      rows.each_with_index do |(_, r), i|
        orig = r["orig"].to_i
        next unless orig.positive?
        raise "Existing batches must stay in order in the plan" unless kept_sorted[i] == orig
      end

      count_now = find_section!(section_key).then { |sec| section_batch_count(sec) }
      set_batch_count!(rows.length, {}, section_key: section_key) if rows.length > count_now

      rows.each_with_index do |(_, r), i|
        shares = process_lead? && r.key?("shares") ? r["shares"].to_h : nil
        set_batch_qty!(i + 1, r["qty"], section_key: section_key, shares: shares, user: user)
      end
    end
    reload
    section_batch_count(find_section!(section_key))
  end

  # Divide `total` parts into the fewest batches that fit `max_per_batch`,
  # as evenly as they can be: 23 at a max of 10 is 8/8/7, not 10/10/3. The
  # client does the same sum live; this is the reference and the test.
  def self.divide_evenly(total, max_per_batch)
    total = total.to_i; max = max_per_batch.to_i
    return [] if total <= 0
    raise "Max per batch must be at least 1" if max < 1
    n    = [(total.to_f / max).ceil, 1].max
    base = total / n
    rem  = total % n
    Array.new(n) { |i| base + (i < rem ? 1 : 0) }
  end

  # Correct one batch's quantity without disturbing the rest of the structure -
  # short loads, scrapped parts, a batch split across two racks.
  #
  # shares: (group lead only) { "WO1234" => "40", "WO1235" => "20" } - how
  # many of each member's parts are on this batch. nil leaves the stored
  # split alone; all-blank/zero clears it (the batch goes back to unsplit,
  # pooled). When any share is given the split must account for the whole
  # batch: shares sum to qty. Names not on the group are ignored. Replaces
  # the old "wos" tick list, which is dropped from the entry on write.
  def set_batch_qty!(batch_number, qty, section_key: "base", shares: nil, user: nil)
    assert_record_open!
    freeze_operations!
    section = find_section!(section_key)
    n = normalise_batch!(batch_number, section: section)

    batches = (section["data"]["batches"] ||= [])
    entry = batches.find { |b| b["number"] == n } || (batches << { "number" => n }).last
    old_qty = entry["qty"]

    # Group lead: the batch qty IS the split. The form posts no qty; it is
    # the sum of the shares. A qty posted alongside shares must still agree.
    split = nil
    if !shares.nil? && process_lead?
      valid = process_group.members.where(voided: false).pluck(:number).map { |num| "WO#{num}" }
      split = shares.to_h.each_with_object({}) do |(wo, q), h|
        next unless valid.include?(wo.to_s)
        h[wo.to_s] = q.to_i if q.to_i > 0
      end
      qty = split.values.sum.to_s if qty.to_s.strip.empty? && split.any?
    end

    new_qty = qty.to_s.strip
    signed  = section_signed_batch_numbers(section).include?(n)
    if signed && new_qty != old_qty.to_s
      # A signed batch's qty can be corrected only while nothing has been
      # released (same gate as undoing a sign-off), never to blank, and the
      # correction is logged on the batch so the record states what changed.
      raise "Batch #{n} is signed off; its quantity cannot be changed once anything is released" unless can_undo_sign_offs?
      raise "Batch #{n} is signed off; its quantity cannot be cleared" if new_qty.empty?
      entry["qty_changes"] = (entry["qty_changes"] || []) + [{
        "from" => old_qty, "to" => new_qty, "at" => Time.current.iso8601, "by" => (user ? signature_for(user) : nil)
      }.compact]
      @correcting_batch_qty = true
    end
    new_qty.empty? ? entry.delete("qty") : entry["qty"] = new_qty

    unless split.nil?
      entry.delete("wos") # legacy tick list superseded
      if split.empty?
        entry.delete("shares")
      else
        total = split.values.sum
        if entry["qty"].present? && total != entry["qty"].to_i
          raise "Batch #{n}: the split (#{split.map { |w, q| "#{w} #{q}" }.join(', ')} = #{total}) " \
                "must add up to the batch qty (#{entry['qty']})"
        end
        entry["shares"] = split
      end
    end
    customised_process_data_will_change!
    save!
  ensure
    @correcting_batch_qty = false
  end

  # Whether this batch's qty can be edited from the page right now: always
  # while unsigned; once signed, only pre-release (see set_batch_qty!).
  def batch_qty_editable?(section, batch_number)
    return true unless section_signed_batch_numbers(section).include?(batch_number.to_i)
    can_undo_sign_offs?
  end

  # Group lead only: how many of member `wo` (display name) are still
  # unallocated in this section, i.e. its WO quantity less its shares on the
  # OTHER batches of the section. The split dropdown runs from here to 0.
  def member_unallocated_in_section(section, batch_number, wo_name, wo_quantity)
    taken = section_batches(section).sum do |b|
      next 0 if b["number"] == batch_number.to_i
      (b["shares"] || {})[wo_name].to_i
    end
    [wo_quantity.to_i - taken, 0].max
  end

  # Parts on batches that are fully signed in this section (every batch-
  # scoped op signed for that batch) - "batched and signed off".
  def section_signed_quantity_total(section)
    section_batch_statuses(section).sum { |n, st| st == :complete ? section_batch_qty(section, n).to_i : 0 }
  end

  # Nothing recorded against this batch in its section: no sign-off, reading
  # or route choice on any op, and no stamped date. Only such a batch may be
  # deleted; a qty alone is not a record.
  def batch_has_records?(section, batch_number)
    key = batch_number.to_i.to_s
    return true if section_batch_date(section, batch_number).present?
    section_ops(section).any? do |o|
      o.dig("sign_offs", key).present? || o.dig("ocv_readings", key).present? ||
        (o["alternate_choices"] || {}).key?(key)
    end
  end

  def batch_deletable?(section, batch_number)
    section_batch_count(section) > 1 && !batch_has_records?(section, batch_number)
  end

  # Remove an empty batch (the accidental "+ Add batch") from a section and
  # close the gap: every batch above it moves down one, and so do the keys
  # of every record on the section's ops - sign_offs, ocv_readings,
  # alternate_choices. The deleted batch has no records by construction, so
  # nothing is lost; the renumbering is logged on the section. The
  # immutability guard yields to @deleting_batch for exactly this save.
  # Returns the batch count after deletion.
  def delete_batch!(batch_number, section_key: "base", user: nil)
    assert_record_open!
    freeze_operations!
    section = find_section!(section_key)
    n = normalise_batch!(batch_number, section: section)
    raise "Batch #{n} cannot be deleted; it is the only batch in this section" if section_batch_count(section) < 2
    raise "Batch #{n} has records (sign-offs, readings or a date) and cannot be deleted" if batch_has_records?(section, n)

    data  = section["data"]
    count = section_batch_count(section)

    shift = ->(h) do
      next h unless h.is_a?(Hash)
      h.each_with_object({}) do |(k, v), out|
        if k == "wo" || k.to_i < n then out[k] = v
        elsif k.to_i > n           then out[(k.to_i - 1).to_s] = v
        end
      end
    end
    section_ops(section).each do |op|
      frozen = find_frozen_operation!(op["position"])
      %w[sign_offs ocv_readings alternate_choices].each do |field|
        frozen[field] = shift.call(frozen[field]) if frozen[field].is_a?(Hash)
      end
    end

    data["batches"] = (data["batches"] || []).reject { |b| b["number"] == n }
                                              .map { |b| b["number"] > n ? b.merge("number" => b["number"] - 1) : b }
    data["batch_count"] = count - 1
    data.delete("parts_per_batch")
    data["batch_deletions"] = (data["batch_deletions"] || []) + [{
      "number" => n, "renumbered_from" => (n + 1..count).to_a, "at" => Time.current.iso8601,
      "by" => (user ? signature_for(user) : nil)
    }.compact]

    customised_process_data_will_change!
    @deleting_batch = true
    save!
    count - 1
  ensure
    @deleting_batch = false
  end

  # Sum of recorded batch quantities. Compared against `quantity` on screen as
  # a display-only check - a typo in one of 120 boxes is otherwise invisible.
  def batched_quantity_total
    section_batched_quantity_total(sections.first)
  end

  # ============================================================================
  # RELEASE COVERAGE - what the process record has actually certified
  # ============================================================================
  #
  # A release note may only release parts that have a complete sign-off
  # THROUGH-LINE: every WO-scoped op signed, and, in every batch section,
  # enough batches signed on every op of that section to cover the quantity.
  # A fork re-batches, so batches cannot be traced across sections; the
  # through-line width is therefore the smallest completed quantity of any
  # section (a part cannot have finished the last section without having
  # finished the ones before it). Reads go through the record OWNER: a
  # grouped member's record lives on the lead and certifies the whole bar.

  # Batches of a section signed on EVERY batch-scoped op in it, with qty and
  # (on a split batch) the per-member shares.
  def completed_section_batches(section)
    owner = process_record_owner
    ops   = owner.section_ops(section)
    return [] if ops.empty?
    (1..owner.section_batch_count(section)).filter_map do |n|
      key = n.to_s
      next nil unless ops.all? { |op| (op["sign_offs"] || {}).key?(key) }
      { batch: key, qty: owner.section_batch_qty(section, key).to_i, shares: owner.section_batch_shares(section, key) }
    end
  end

  # Every WO-scoped op (contract review, incoming inspection...) signed.
  # Nothing is certified until these are.
  def wo_scoped_ops_signed?
    owner = process_record_owner
    ops   = owner.operations_for_display || []
    return false if ops.empty?
    ops.select { |op| owner.wo_scoped_operation?(op) }
       .all? { |op| (op["sign_offs"] || {}).key?("wo") }
  end

  # Width of the sign-off through-line: parts certified end to end, for the
  # BAR (the whole tank load on a grouped record).
  def signed_off_quantity
    return 0 unless wo_scoped_ops_signed?
    process_record_owner.sections.map { |section| completed_section_batches(section).sum { |b| b[:qty] } }.min || 0
  end

  # This works order's OWN certified width on a grouped record, or nil when
  # the record can't say.
  #
  # A grouped bar's record certifies the load; whether it can certify each
  # member separately depends on the operator having recorded how many of
  # whose parts went into each batch (section_batch_shares). The answer is
  # per-WO only when EVERY completed batch in EVERY section is split - one
  # unsplit batch and the through-line can't be traced to a member, so the
  # record falls back to pooled headroom (signed_off_quantity minus the whole
  # bar's releases, shared out at release time). Solo WOs return nil too:
  # the bar IS the WO, pooled and own are the same number.
  def own_signed_off_quantity
    return nil unless grouped?
    return 0 unless wo_scoped_ops_signed?
    widths = process_record_owner.sections.map do |section|
      batches = completed_section_batches(section)
      return nil if batches.any? { |b| b[:shares].nil? }
      batches.sum { |b| b[:shares][display_name].to_i }
    end
    widths.min || 0
  end

  # True when the record can vouch for this WO's parts on their own.
  def split_record?
    !own_signed_off_quantity.nil?
  end

  # Quantity already released against this record by active RNs - across the
  # bar for a grouped WO, since the record certifies the whole tank load.
  def released_quantity_against_record(except: nil)
    scope = grouped? ? ReleaseNote.where(works_order_id: process_group.works_orders.where(voided: false).select(:id)) : release_notes
    scope = scope.active
    scope = scope.where.not(id: except.id) if except&.persisted?
    scope.sum(:quantity_accepted) + scope.sum(:quantity_rejected)
  end

  # This WO's own active releases (rejected count - they went through the
  # tanks regardless).
  def own_released_quantity(except: nil)
    scope = release_notes.active
    scope = scope.where.not(id: except.id) if except&.persisted?
    scope.sum(:quantity_accepted) + scope.sum(:quantity_rejected)
  end

  # What the record will let this WO release right now. Per-WO when the
  # record is split (own share minus own releases); otherwise the pooled
  # figure for the whole bar - in which case a caller sizing several members
  # of one group must deduct each allocation before sizing the next (see
  # CustomerOrder#bookout_candidates).
  def certified_unreleased_quantity(except: nil)
    own = own_signed_off_quantity
    if own
      own - own_released_quantity(except: except)
    else
      signed_off_quantity - released_quantity_against_record(except: except)
    end
  end

  # ============================================================================
  # IN-LINE FILM THICKNESS (paperless aero/defence)
  # ============================================================================
  #
  # Film thickness is recorded on the process record - foil verification op
  # for anodic, ENP op for ENP - as an OCV field per batch (FilmThickness).
  # The release note does not copy it; it stores REFERENCES to the (op, batch)
  # rows it certifies and reads the readings from here.

  # True when this WO's thickness is recorded in-line rather than on the RN
  # form. This is a DATA-MECHANISM gate, so it resolves through the record
  # owner: a grouped member's paperless_record? is deliberately false (its
  # page renders no record UI), but its thickness still lives in-line on the
  # lead's record - the member's release notes must reference it, not demand
  # manual entry. Requires the owner's record to actually carry the field -
  # a WO frozen before the field existed keeps the RN form, so in-flight
  # work is never stranded between the two mechanisms.
  def inline_thickness_record?
    return false unless aerospace_defense?
    owner = process_record_owner
    owner.paperless_record? && owner.film_thickness_ops.any?
  end

  # Customers who need their own 8 readings on their own release note even
  # when several works orders share a bar. Hard-coded by name, like the
  # CofC layout in release_notes/pdf.html.erb.
  def thickness_per_works_order?
    customer_order&.customer&.name.to_s.include?("Lufthansa")
  end

  # Works orders a per-WO thickness set must cover: the bar's members for a
  # grouped record, otherwise just this one. [{ wo:, label: }]
  #
  # section/batch: narrow to the WOs recorded as being ON that batch
  # (section_batch_wos). A rework batch on a fully-released bar carries one
  # member's single part, not the whole manifest - it must not demand 8
  # readings from every WO on the group.
  def thickness_member_labels(section: nil, batch: nil)
    owner = process_record_owner
    members = owner.grouped? ? owner.process_group.members.where(voided: false).to_a : [owner]
    if section && batch
      on_batch = owner.section_batch_wos(section, batch)
      members = members.select { |w| on_batch.include?(w.display_name) } if on_batch.any?
    end
    members.map { |w| { wo: w.display_name, label: "#{w.display_name} · #{w.part_number}" } }
  end

  # Ops carrying an in-line thickness field, in sequence order. Frozen if the
  # record has started, live otherwise (so the gate above answers before the
  # first write).
  def film_thickness_ops
    operations_for_display.select { |op| FilmThickness.thickness_op?(op) }
  end

  # Does the NADCAP sample plan (MIL-PRF-8625F Type III) apply to this
  # thickness op? The spec test lives in FilmThickness; which TREATMENT a
  # foil op belongs to does not - the op's id is FOIL_VERIFICATION and says
  # nothing about hard vs chromic - so it is resolved here from the part:
  # foil ops appear once per anodic treatment in treatment order
  # (Part#add_treatment_cycle), so the i-th anodic foil op is the i-th
  # anodic treatment. Same mapping ReleaseNote#expand_certified_batches
  # uses to attribute readings. This is the ONE gate for the process record
  # card, sign-off validation and RN expansion - they must never diverge.
  def nadcap_for_op?(op)
    return false unless FilmThickness.field_for(op) == FilmThickness::ANODIC_FIELD
    return false unless FilmThickness.nadcap_sampling_specification?(specification)

    owner      = process_record_owner
    anodic_ops = owner.film_thickness_ops.select { |o| FilmThickness.field_for(o) == FilmThickness::ANODIC_FIELD }
    idx        = anodic_ops.index { |o| o["position"].to_i == op["position"].to_i }
    return false if idx.nil?

    types = (owner.part&.send(:parse_treatments_data) || [])
              .map { |t| t["type"].to_s }
              .select { |t| ANODIC_TREATMENT_TYPES.include?(t) }
    types[idx] == "hard_anodising"
  rescue => e
    Rails.logger.error "nadcap_for_op? WO#{number} op #{op['position']}: #{e.message}"
    false
  end

  ANODIC_TREATMENT_TYPES = %w[chromic_anodising hard_anodising standard_anodising].freeze

  # (op, batch) rows whose thickness op is signed off with a recorded set.
  # Returns [{ op:, batch: "1", qty: n }, ...] - one entry per (op, batch), so
  # a two-treatment part yields two entries per batch.
  def certified_thickness_batches
    owner = process_record_owner
    owner.film_thickness_ops.flat_map do |op|
      section = owner.section_for_op(op)
      (op["sign_offs"] || {}).keys.filter_map do |key|
        row = (op["ocv_readings"] || {})[key] || {}
        next nil if row[FilmThickness.field_for(op)].to_s.strip.empty?
        { op: op, batch: key, qty: owner.section_batch_qty(section, key).to_i }
      end
    end
  end

  # Uniform hash shape for the show page, frozen or live.
  def operations_for_display
    frozen_operations || operations_with_auto_ops.map.with_index(1) do |op, i|
      operation_snapshot(op, i)
    end
  end

  def freeze_operations!
    return frozen_operations if operations_frozen?

    ops = operations_with_auto_ops.map.with_index(1) { |op, i| operation_snapshot(op, i) }
    raise "Cannot freeze: no operations available for WO#{number}" if ops.empty?
    # Checklist items are NOT embedded: the marker resolves to the current form
    # issue at render time, keeping reviews correctable and current. The issue
    # answered against is recorded with the responses; git history holds what
    # each issue said.

    data = customised_process_data || {}
    merged = data.merge(
      "operations" => ops,
      "batch_count" => (data["batch_count"] || 1),
      "batches" => (data["batches"] || [])
    )
    # A group lead's record certifies the whole tank load, so the record
    # itself states what was on the bar. Freezing also locks membership -
    # ProcessGroup#frozen? reads this snapshot's existence off the lead.
    merged["group"] = {
      "number" => process_group.display_name,
      "members" => process_group.manifest
    } if process_lead?
    self.customised_process_data = merged
    save!
    frozen_operations
  end

  # Each operation has a batch DOMAIN: the whole works order (contract review
  # and incoming inspection precede batching), or every batch of the SECTION
  # the operation sits in. This is the extension point the original comment
  # promised: an op maps to its set of sign-off keys, nothing else changes.
  def sign_off_keys_for(op)
    return ["wo"] if wo_scoped_operation?(op)
    (1..section_batch_count(section_for_op(op))).map(&:to_s)
  end

  # Operations whose sign-off certifies the works order rather than a batch.
  # Contract review happens at booking; incoming inspection counts and examines
  # the delivery as it arrives. Both land before the work is split into batches,
  # so neither has a batch to be signed against.
  WO_SCOPED_OPERATION_IDS = %w[CONTRACT_REVIEW INCOMING_INSPECT].freeze

  def wo_scoped_operation?(op)
    op["process_type"] == "contract_review" ||
      WO_SCOPED_OPERATION_IDS.include?(op["id"])
  end

  # Which of an operation's OCV fields must carry a value before this row can
  # be signed off. `optional` fields never block; a field with a `required_if`
  # rule blocks only when the rest of the row reads the way the rule names -
  # first failure detail matters once the water-break test says FAIL, and is
  # noise on a pass. Everything else is required, as before.
  def required_ocv_fields(spec, row)
    optional = (spec["optional"] || []).map(&:to_s)
    conditions = spec["required_if"] || {}

    (spec["fields"] || []).map(&:to_s).reject do |field|
      next true if optional.include?(field)

      rule = conditions[field]
      next false if rule.blank?

      rule.none? do |other, wanted|
        actual = row[other.to_s].to_s.strip.upcase
        Array(wanted).map { |w| w.to_s.strip.upcase }.include?(actual)
      end
    end
  end

  def sign_off_operation!(position, batch_number, user)
    assert_record_open!
    freeze_operations!
    op = find_frozen_operation!(position)
    op["sign_offs"] ||= {}

    wo_scoped = wo_scoped_operation?(op)
    section = wo_scoped ? nil : section_for_op(op)
    key = wo_scoped ? "wo" : normalise_batch!(batch_number, section: section).to_s
    label = wo_scoped ? "" : " batch #{key}"
    raise "Operation #{position}#{label} already signed off" if op["sign_offs"][key].present?

    # A sign-off certifies a complete record. Batch-scoped ops need their
    # SECTION's batch quantity set; WO-scoped ops (contract review, incoming
    # inspection) don't - batches may not physically exist yet.
    if !wo_scoped && section_batch_qty(section, key).blank?
      where = section["key"] == "base" ? "top of the operations list" : "fork header at op #{section['from']}"
      raise "Enter a quantity for batch #{key} (#{where}) before signing off"
    end
    # Which route this batch ran: the primary unless the operator chose an
    # alternate. Stamped explicitly so the frozen record states it even when
    # the answer is "the primary".
    if alternates_for(op).any?
      (op["alternate_choices"] ||= {})[key] = alternate_choice(op, key)
    end
    eop = effective_operation(op, key)

    if eop["ocv"].present?
      spec = eop["ocv"]
      row = (op.dig("ocv_readings", key) || {}).dup

      # A field with a declared stand-in is recorded as absent rather than
      # blocking the sign-off: "Not recorded" is a statement about the batch,
      # an empty box only says nobody has got to it yet.
      (spec["blank_as"] || {}).each do |field, value|
        row[field.to_s] = value if row[field.to_s].to_s.strip.empty?
      end

      missing = required_ocv_fields(spec, row).select { |f| row[f].to_s.strip.empty? }
      if missing.any?
        raise "Record #{missing.map { |f| ocv_field_label(spec, f) }.join(', ')}#{wo_scoped ? '' : " for batch #{key}"} before signing off operation #{position}"
      end

      # A choice field (which vat the batch went in) certifies a fact the
      # instruction permits - never a free-typed one.
      assert_option_values!(spec, row, position)

      # In-line film thickness (foil verification / ENP ops): a sign-off
      # certifies a COMPLETE set, not merely a non-empty box. Same rules the
      # release note applied when it captured these - see FilmThickness.
      if FilmThickness.thickness_op?(eop)
        problems = FilmThickness.row_errors(
          eop, row,
          parts_per_batch: (wo_scoped ? nil : section_batch_qty(section, key)),
          nadcap: nadcap_for_op?(op),
          per_wo: (thickness_per_works_order? ? thickness_member_labels(section: section, batch: key).map { |m| m[:wo] } : nil)
        )
        if problems.any?
          raise "Film thickness for batch #{key} is incomplete: #{problems.first} (operation #{position})"
        end
      end

      if row != (op.dig("ocv_readings", key) || {})
        (op["ocv_readings"] ||= {})[key] = row
        op["ocv_recorded_by"] ||= signature_for(user)
      end

      items = OperationLibrary::ContractReviewOperations.resolve_checklist(eop["ocv"]["checklist"])
      if items.any?
        answered = op["checklist_responses"] || {}
        unanswered = items.reject { |i| answered.dig(i["id"], "answer").present? }
        if unanswered.any?
          raise "Answer all checklist items before signing off contract review (#{unanswered.length} remaining)"
        end
      end
    end

    op["sign_offs"][key] = signature_for(user)
    stamp_batch_date(key.to_i, section: section) unless wo_scoped
    customised_process_data_will_change!
    save!
    remember_part_checklist_answers(op)
  end

  # When a sign-off was made, for display. Stamps made before "at" was
  # recorded fall back to the batch date stamped at the same moment (so a
  # date, no time); WO-scoped sign-offs from that era have nothing.
  def sign_off_time(op, key)
    so = op.dig("sign_offs", key.to_s)
    return nil if so.blank?
    return Time.zone.parse(so["at"]) if so["at"].present?
    return nil if key.to_s == "wo"
    date = section_batch_date(section_for_op(op), key)
    date.present? ? Date.parse(date) : nil
  rescue ArgumentError
    nil
  end

  # Who a mark on the process record belongs to. A sub-user is a named
  # operator who unlocked this terminal with a PIN: they sign in their own
  # name, with the account they came in through recorded alongside so the
  # chain from mark back to login is never broken. Marks made before
  # sub-users existed carry no "kind" key and read back as account sign-offs,
  # which is exactly what they were.
  def signature_for(actor)
    stamp = { "id" => actor.id, "name" => actor.display_name, "at" => Time.current.iso8601 }
    if actor.is_a?(SubUser)
      stamp["kind"] = "sub_user"
      stamp["via"]  = Current.user&.display_name
    end
    stamp
  end

  # responses: { item_id => {"answer" => "YES"/"NO", "comment" => "..."} }.
  # Sliced against the op's checklist item ids; blank answers dropped.
  def save_checklist_responses!(position, responses, user)
    assert_record_open!
    freeze_operations!
    op = find_frozen_operation!(position)
    items = OperationLibrary::ContractReviewOperations.resolve_checklist(op.dig("ocv", "checklist"))
    raise "Operation #{position} has no checklist" if items.blank?

    ids = items.map { |i| i["id"] }
    existing = op["checklist_responses"] || {}
    cleaned = {}
    (responses || {}).each do |item_id, r|
      next unless ids.include?(item_id.to_s)
      answer = r["answer"].to_s.strip.upcase
      next unless %w[YES NO].include?(answer)
      item = items.find { |i| i["id"] == item_id.to_s }
      # A YES already on this WO's record predates the rule and stands.
      if answer == "YES" && existing.dig(item_id.to_s, "answer") != "YES" &&
         (why = OperationLibrary::ContractReviewOperations.yes_blocker(item, part))
        raise "Checklist item #{items.index(item) + 1} cannot be YES: #{why}"
      end
      cleaned[item_id.to_s] = { "answer" => answer, "comment" => r["comment"].to_s.strip }
    end

    op["checklist_responses"] = cleaned
    op["checklist_issue"] = OperationLibrary::ContractReviewOperations::ISSUE
    op["checklist_completed_by"] = signature_for(user)
    customised_process_data_will_change!
    save!
  end

  # Checklist values for display: explicit responses on this WO, falling back
  # to the part's remembered answers for part-scoped items.
  def checklist_prefill(op)
    responses = op["checklist_responses"] || {}
    memory = part&.customisation_data&.dig("contract_review_memory") || {}
    OperationLibrary::ContractReviewOperations.resolve_checklist(op.dig("ocv", "checklist")).each_with_object({}) do |item, out|
      id = item["id"]
      if responses[id].present?
        out[id] = responses[id].merge("from_memory" => false)
      elsif item["scope"] == "part" && memory[id].present?
        out[id] = { "answer" => memory[id]["answer"], "comment" => memory[id]["comment"], "from_memory" => true }
      end
    end
  end

  # readings: { "1" => {field => value}, "2" => ... } keyed by batch number.
  # Values are sliced against the op's OCV spec fields; fully blank rows dropped.
  def save_ocv_readings!(position, readings, user)
    assert_record_open!
    freeze_operations!
    op = find_frozen_operation!(position)
    raise "Operation #{position} has no OCV spec" if op["ocv"].blank? && alternates_for(op).none? { |a| a["ocv"].present? }

    valid_keys = sign_off_keys_for(op)
    cleaned = {}
    (readings || {}).each do |batch_key, row|
      next unless valid_keys.include?(batch_key.to_s)
      # Fields are those of the route THIS batch is running - an alternate
      # ramp may carry different voltage checkpoints to the primary.
      spec = effective_operation(op, batch_key.to_s)["ocv"] || {}
      allowed = (spec["fields"] || []).map(&:to_s)
      values = row.to_h.slice(*allowed).transform_values { |v| v.to_s.strip }
      # A tampered select (or a stale page after a route change) must not
      # write a vat the instruction never offered.
      assert_option_values!(spec, values, position)
      cleaned[batch_key.to_s] = values unless values.values.all?(&:blank?)
    end

    # MERGE, never replace. The page posts only the batch being worked on, so
    # a wholesale assignment would delete every batch absent from the form.
    existing = op["ocv_readings"] || {}
    locked = (op["sign_offs"] || {}).keys.select { |k| cleaned.key?(k) && cleaned[k] != existing[k] }
    if locked.any?
      raise "Batch #{locked.join(', ')} is signed off; its readings cannot be changed"
    end

    op["ocv_readings"] = existing.merge(cleaned)
    op["ocv_recorded_by"] = signature_for(user)
    customised_process_data_will_change!
    save!
  end

  # ---------------------------------------------------------------------------
  # Choice fields: an OCV field whose spec carries "options" => { field =>
  # [values] } records ONE permitted value rather than a reading. Today that
  # is "vat_used" on a hard anodise offering several vats (see
  # OperationLibrary::AnodisingHard.with_vat_used); the mechanism is generic.
  # ---------------------------------------------------------------------------

  # Permitted values for a choice field on this spec; [] for a free field.
  def ocv_field_options(spec, field)
    Array((spec || {}).dig("options", field.to_s)).map(&:to_s)
  end

  # Human label for an OCV field: the spec's own label if it declares one,
  # otherwise the humanised field name (matches how errors always read).
  def ocv_field_label(spec, field)
    (spec || {}).dig("labels", field.to_s).presence || field.to_s.humanize
  end

  # The vat this batch actually went in, as recorded on the op's readings.
  # nil until the operator has picked one; for a single-vat op there is no
  # choice field and the vat is simply the op's only vat_numbers entry.
  def vat_used_for(op, batch_key)
    eop = effective_operation(op, batch_key.to_s)
    recorded = op.dig("ocv_readings", batch_key.to_s, "vat_used").to_s.strip
    return recorded if recorded.present?

    vats = Array(eop["vat_numbers"])
    vats.length == 1 ? vats.first.to_s : nil
  end

  # Refuse any choice field holding a value the spec does not list. Blank is
  # not judged here - required_ocv_fields decides whether blank blocks a
  # sign-off; this only guarantees that whatever IS recorded was permitted.
  def assert_option_values!(spec, row, position)
    ((spec || {})["options"] || {}).each do |field, choices|
      value = row[field.to_s].to_s.strip
      next if value.empty?
      permitted = Array(choices).map(&:to_s)
      next if permitted.include?(value)
      raise "#{ocv_field_label(spec, field)} '#{value}' is not permitted on operation #{position} (choose from #{permitted.join(', ')})"
    end
  end

  # ---------------------------------------------------------------------------
  # Alternate routes: an op frozen with "alternates" may be run as any one of
  # [primary, *alternates]. The choice is per batch (two batches of one WO
  # can go in different vats), defaults to the primary, and is locked by the
  # batch's sign-off. Everything that reads an op's text or OCV spec for a
  # given batch goes through effective_operation so the two never diverge.
  # ---------------------------------------------------------------------------

  def alternates_for(op)
    Array(op["alternates"])
  end

  # 0 = primary, n = alternates[n - 1]. Out-of-range stored values (an
  # alternate removed pre-freeze, say) read as the primary rather than raising.
  def alternate_choice(op, batch_key)
    idx = op.dig("alternate_choices", batch_key.to_s).to_i
    idx.between?(0, alternates_for(op).length) ? idx : 0
  end

  # Labels for the route selector: [label, index]. Vat first, since that is
  # what the operator is choosing between.
  def route_options_for(op)
    [op, *alternates_for(op)].map.with_index do |o, i|
      vats = Array(o["vat_numbers"])
      label = vats.any? ? "Vat #{vats.join('/')}" : (o["display_name"].presence || "Route #{i + 1}")
      label += " (primary)" if i.zero?
      [label, i]
    end
  end

  # The op as it reads for one batch: primary fields overlaid with the chosen
  # alternate's text / OCV spec / vat numbers / identity. Never mutates the
  # frozen op - readings, sign-offs and notes still live on `op` itself.
  def effective_operation(op, batch_key)
    idx = alternate_choice(op, batch_key)
    return op if idx.zero?

    alt = alternates_for(op)[idx - 1]
    op.merge(alt.slice("id", "display_name", "operation_text", "vat_numbers", "target_thickness", "ocv"))
  end

  def choose_alternate!(position, batch_number, index, user)
    assert_record_open!
    freeze_operations!
    op = find_frozen_operation!(position)
    raise "Operation #{position} has no alternates" if alternates_for(op).empty?

    wo_scoped = wo_scoped_operation?(op)
    section = wo_scoped ? nil : section_for_op(op)
    key = wo_scoped ? "wo" : normalise_batch!(batch_number, section: section).to_s
    raise "Operation #{position} batch #{key} is signed off; its route cannot be changed" if op.dig("sign_offs", key).present?

    idx = index.to_i
    raise "No such route for operation #{position}" unless idx.between?(0, alternates_for(op).length)

    # Changing route discards readings taken against the old one - the
    # fields may not even exist on the new spec, and a half-row from another
    # ramp on this record would be worse than an empty one. Nothing is signed
    # (checked above), so nothing certified is lost.
    if alternate_choice(op, key) != idx && op.dig("ocv_readings", key).present?
      op["ocv_readings"].delete(key)
    end

    (op["alternate_choices"] ||= {})[key] = idx
    op["alternate_chosen_by"] = signature_for(user)
    customised_process_data_will_change!
    save!
  end

  # Append a context note to an operation - the digital margin annotation
  # ("customer approved concession CN123 by phone", "jig 2 in repair, jig 4
  # used"). Rare by design. Append-only: the immutability guard refuses any
  # edit or removal of an existing note, so a wrong note is superseded by a
  # later one, never erased. Adding a note freezes the record like every
  # other mutator - a note is part of the record it annotates.
  def add_operation_note!(position, text, user)
    assert_record_open!
    text = text.to_s.strip
    raise "Note cannot be blank" if text.blank?
    raise "Note too long (2000 character limit)" if text.length > 2000

    freeze_operations!
    op = find_frozen_operation!(position)
    note = { "text" => text, "at" => Time.current.iso8601, "by" => signature_for(user) }
    op["notes"] = (op["notes"] || []) + [note]
    customised_process_data_will_change!
    save!
    note
  end

  # Undo a sign-off made in error - almost always the wrong person signed in
  # (shared terminal, previous operator's PIN still live). Allowed only while
  # NOTHING has been released against this works order: the same test that
  # gates discarding, because once parts have left the building the record
  # they left under is history. The undone signature is never erased - it
  # moves to an append-only "sign_off_undos" breadcrumb recording who was
  # signed, who undid it and when, so the record shows the correction rather
  # than hiding the mistake. Readings stay recorded and simply unlock (the
  # lock derives from the sign-off's presence); the batch date stays - the
  # work happened on that date, only the signature was wrong.
  def undo_sign_off!(position, batch_key, user)
    assert_record_open!
    unless can_undo_sign_offs?
      raise "WO#{number} has release notes; its sign-offs are part of the released record"
    end

    op = find_frozen_operation!(position)
    key = batch_key.to_s
    so = op.dig("sign_offs", key)
    label = key == "wo" ? "" : " batch #{key}"
    raise "Operation #{position}#{label} is not signed off" if so.blank?

    entry = { "batch" => key, "was" => so,
              "at" => Time.current.iso8601, "by" => signature_for(user) }
    op["sign_off_undos"] = (op["sign_off_undos"] || []) + [entry]
    op["sign_offs"].delete(key)
    customised_process_data_will_change!

    @undoing_sign_off = true
    save!
    entry
  ensure
    @undoing_sign_off = false
  end

  # Same release test as can_discard_process_record?, minus the frozen-record
  # requirement (checked where it matters). Once anything is released the
  # record is what the parts shipped under - corrections stop.
  def can_undo_sign_offs?
    return false if grouped_member?
    return false unless operations_frozen?
    if process_lead?
      process_group.record_open? &&
        process_group.works_orders.all? { |wo| wo.release_notes.empty? }
    else
      is_open && !voided? && release_notes.empty?
    end
  end

  # Every process-record mutator calls this first: a closed (or voided) works
  # order's record is complete and read-only. Viewing stays open forever via
  # paperless_record?; this is the write-side half of that split. Controller
  # endpoints rescue the raise into a redirect alert.
  def assert_record_open!
    if grouped_member?
      raise "WO#{number} shares its process record with #{process_group.display_name}; " \
            "record against WO#{process_record_owner.number}"
    end
    if process_lead?
      # The lead may close itself (its own part released and invoiced) while
      # the rest of the bar is still being processed - the RECORD stays open
      # until every member is done.
      unless process_group.record_open?
        raise "#{process_group.display_name} is complete; its process record is read-only"
      end
      raise "WO#{number} is voided; its process record is read-only" if voided?
      return
    end
    raise "WO#{number} is closed; its process record is read-only" unless is_open
    raise "WO#{number} is voided; its process record is read-only" if voided?
  end

  def find_frozen_operation!(position)
    op = frozen_operations&.find { |o| o["position"] == position.to_i }
    raise "No operation at position #{position} on WO#{number}" unless op
    op
  end

  # ── Order acknowledgement ──────────────────────────────────────────────

  def contract_review_operation
    frozen_operations&.find { |o| o["process_type"] == "contract_review" || o["id"] == "CONTRACT_REVIEW" }
  end

  # A grouped member has no record of its own - its contract review is the
  # lead's, so it reads the lead's sign-off.
  def contract_review_signed?
    op = process_record_owner.contract_review_operation
    op.present? && op.dig("sign_offs", "wo").present?
  end

  # Send the customer's order acknowledgement once every live works order on
  # this customer order has passed contract review. One email covers every
  # WO on the order not yet acknowledged; a WO booked onto the order later
  # gets its own when its review is signed. acknowledged_at makes this
  # idempotent, so it's safe to call from every contract-review sign-off.
  #
  # Returns :sent, or a symbol saying why nothing went. Never raises: a mail
  # failure must not undo a sign-off.
  def acknowledge_order!(cc_user: nil)
    order = customer_order
    live  = order.works_orders.active.to_a
    return :pending       unless live.all?(&:contract_review_signed?)
    unsent = live.reject(&:acknowledged_at)
    return :already_sent  if unsent.empty?
    return :no_recipients unless order.customer.buyer_emails.any?

    cc = cc_user.respond_to?(:email_address) ? cc_user.email_address : nil
    OrderAcknowledgementMailer.order_confirmation(order, unsent, cc: cc).deliver_now
    WorksOrder.where(id: unsent.map(&:id)).update_all(acknowledged_at: Time.current)
    Rails.logger.info "Order acknowledgement sent for #{order.customer.name} (Order #{order.number}) " \
                      "covering #{unsent.map(&:display_name).join(', ')} to #{order.customer.buyer_emails.join(', ')}#{" cc #{cc}" if cc}"
    :sent
  rescue => e
    Rails.logger.error "Order acknowledgement failed for Order #{customer_order&.number}: #{e.class}: #{e.message}"
    Rails.logger.error e.backtrace.first(3).join("\n")
    :failed
  end

  private

  def expire_contract_review_count
    Rails.cache.delete(ShopSectionBoard::CONTRACT_REVIEW_COUNT_CACHE_KEY)
  end

  def operation_snapshot(op, position)
    ocv = resolve_ocv_spec(op.try(:ocv), op.id, op.operation_text)
    snapshot = {
      "position" => position,
      "id" => op.id,
      "display_name" => (op.respond_to?(:display_name) ? op.display_name : op.id),
      # Legacy paper blanks ("**Monitoring:** Batch ___: Time ___ Temp ___°C")
      # never freeze into a record: capture is the OCV spec's job. Text
      # without the block passes through untouched.
      "operation_text" => OperationLibrary::OcvSpecs.strip_legacy_blanks(op.operation_text),
      "process_type" => (op.respond_to?(:process_type) ? op.process_type : nil),
      "target_thickness" => (op.respond_to?(:target_thickness) ? op.target_thickness : nil),
      "vat_numbers" => (op.respond_to?(:vat_numbers) ? (op.vat_numbers || []) : []),
      "ocv" => (ocv.respond_to?(:deep_stringify_keys) ? ocv.deep_stringify_keys : ocv),
      "sign_offs" => {},
      "ocv_readings" => {}
    }

    # Alternates freeze verbatim alongside the primary, each with its own
    # resolved OCV spec (same fallback rule as above), so the record holds
    # every instruction the batch may have been run to.
    alts = op.try(:alternates)
    if alts.present?
      snapshot["alternates"] = alts.map do |a|
        a_ocv = resolve_ocv_spec(a["ocv"], a["id"], a["operation_text"])
        {
          "id" => a["id"],
          "display_name" => a["display_name"],
          "operation_text" => OperationLibrary::OcvSpecs.strip_legacy_blanks(a["operation_text"]),
          "vat_numbers" => a["vat_numbers"] || [],
          "process_type" => a["process_type"],
          "target_thickness" => a["target_thickness"],
          "ocv" => (a_ocv.respond_to?(:deep_stringify_keys) ? a_ocv.deep_stringify_keys : a_ocv)
        }
      end
    end
    snapshot
  end

  # The OCV spec an op freezes with. Three rules, in order:
  #   1. An explicit spec wins - a part may deliberately declare a nil-field
  #      or custom shape and that is the instruction.
  #   2. EXCEPT a stale foil verification spec. Every Lufthansa part is a copy
  #      of one route, and the copy carried FoilVerification's spec verbatim
  #      from before the in-line thickness field existed; a library op locked
  #      then is stale the same way. Frozen as-is, the record has a foil op
  #      but no thickness op: no card, no Elcometer toolbar, and the release
  #      note falls back to asking for readings it can no longer trace. The
  #      current spec is a strict superset of the stale one (meter no, foil
  #      values and measured foils are its prefix), so upgrading loses
  #      nothing recorded against it. The parts were repaired in place too;
  #      this is the guard against the next copy.
  #   3. No spec at all: the aero/defence pattern fallback, so a renamed
  #      library id or custom static op still captures rather than freezing
  #      record-less.
  def resolve_ocv_spec(ocv, id, text)
    return OperationLibrary::FoilVerification.ocv_spec if stale_foil_spec?(ocv)
    return ocv unless ocv.nil?
    return nil unless defined?(OperationLibrary::OcvSpecs)
    OperationLibrary::OcvSpecs.fallback_for(id, text, aerospace_defense: aerospace_defense?)
  end

  # A foil verification capture shape (meter no + foil values) that predates
  # the in-line film thickness field. Accepts symbol- or string-keyed specs.
  def stale_foil_spec?(ocv)
    return false unless ocv.is_a?(Hash)
    fields = Array(ocv["fields"] || ocv[:fields]).map(&:to_s)
    fields.include?("meter_no") && !fields.include?(FilmThickness::ANODIC_FIELD)
  end

  def normalise_batch!(batch_number, section: nil)
    n = batch_number.to_i
    count = section ? section_batch_count(section) : process_batch_count
    where = (section && section["key"] != "base") ? "this section's batch count" : "this WO's batch count"
    raise "Batch #{batch_number} is outside #{where} (#{count})" unless (1..count).cover?(n)
    n
  end

  # Highest batch number carrying any record (sign-off, reading, or date) -
  # batch count cannot be reduced below this.
  # Only DATED batches count as records here: a batch that merely has a
  # planned quantity carries nothing. Base section only - each fork guards its
  # own restructuring through section_highest_recorded_batch.
  def highest_recorded_batch
    section_highest_recorded_batch(sections.first)
  end

  # On signing off a checklist op, part-scoped answers are remembered on the
  # part and pre-filled on future WOs. Convenience, not record: failure here
  # never unwinds the sign-off.
  def remember_part_checklist_answers(op)
    items = OperationLibrary::ContractReviewOperations.resolve_checklist(op.dig("ocv", "checklist"))
    responses = op["checklist_responses"] || {}
    return if items.empty? || responses.empty? || part.nil?

    part_ids = items.select { |i| i["scope"] == "part" }.map { |i| i["id"] }
    to_remember = responses.slice(*part_ids)
    return if to_remember.empty?

    data = part.customisation_data || {}
    memory = data["contract_review_memory"] || {}
    to_remember.each do |id, r|
      memory[id] = { "answer" => r["answer"], "comment" => r["comment"], "source_wo" => number, "on" => Date.current.iso8601 }
    end
    part.update!(customisation_data: data.merge("contract_review_memory" => memory))
  rescue => e
    Rails.logger.error "Part checklist memory writeback failed for WO#{number}: #{e.message}"
  end

  def stamp_batch_date(batch_number, section: nil)
    section ||= sections.first
    batches = (section["data"]["batches"] ||= [])
    entry = batches.find { |b| b["number"] == batch_number } || (batches << { "number" => batch_number }).last
    entry["date"] ||= Date.current.iso8601
  end

  public


  # For backwards compatibility - delegate to operations_with_auto_ops
  def operations_text
    operations_with_auto_ops.map.with_index(1) do |operation, index|
      "Operation #{index}: #{operation.operation_text}"
    end.join("\n\n")
  end

  def operations_summary
    ops = operations_with_auto_ops
    return "No operations configured" if ops.empty?
    ops.map(&:display_name).join(" → ")
  end

  # Treatment information for route cards
  def anodising_types
    part&.anodising_types || []
  end

  def target_thicknesses
    part&.target_thicknesses || []
  end

  def alloys
    part&.alloys || []
  end

  def anodic_classes
    part&.anodic_classes || []
  end

  # Release management
  def release_quantity(quantity_to_release, user:, remarks: nil)
    return false unless can_be_released?
    return false if quantity_to_release <= 0
    return false if quantity_to_release > unreleased_quantity

    ActiveRecord::Base.transaction do
      # Create release note
      release_note = release_notes.create!(
        number: next_release_note_number,
        issued_by: user,
        date: Date.current,
        quantity_accepted: quantity_to_release,
        quantity_rejected: 0,
        remarks: remarks
      )

      # Update quantity released
      new_quantity_released = quantity_released + quantity_to_release
      update!(quantity_released: new_quantity_released)

      release_note
    end
  end

  def reject_quantity(quantity_rejected, user:, remarks: nil)
    return false unless can_be_released?
    return false if quantity_rejected <= 0
    return false if quantity_rejected > unreleased_quantity

    ActiveRecord::Base.transaction do
      release_note = release_notes.create!(
        number: next_release_note_number,
        issued_by: user,
        date: Date.current,
        quantity_accepted: 0,
        quantity_rejected: quantity_rejected,
        remarks: remarks
      )

      # Update quantity released (rejected quantity still counts as "released")
      new_quantity_released = quantity_released + quantity_rejected
      update!(quantity_released: new_quantity_released)

      release_note
    end
  end

  def mixed_release(quantity_accepted, quantity_rejected, user:, remarks: nil)
    total_quantity = quantity_accepted + quantity_rejected
    return false unless can_be_released?
    return false if total_quantity <= 0
    return false if total_quantity > unreleased_quantity

    ActiveRecord::Base.transaction do
      release_note = release_notes.create!(
        number: next_release_note_number,
        issued_by: user,
        date: Date.current,
        quantity_accepted: quantity_accepted,
        quantity_rejected: quantity_rejected,
        remarks: remarks
      )

      # Update quantity released
      new_quantity_released = quantity_released + total_quantity
      update!(quantity_released: new_quantity_released)

      release_note
    end
  end

  # Calculate quantity released from release notes
  def calculate_quantity_released!
    total = release_notes.active.sum(:quantity_accepted) + release_notes.active.sum(:quantity_rejected)
    update_column(:quantity_released, total)

    # IMPORTANT: Manually trigger flag update since update_column bypasses callbacks
    update_is_fully_released_flag

    # update_column also bypasses the after_update auto-close, which is why
    # fully-released WOs sat open forever with stale customer-order counts.
    # Sync here (close on full release, reopen if a voided RN leaves parts
    # unreleased) and refresh the order's counter cache directly.
    sync_open_status!
  end

  # Route card information for shop floor
  def route_card_data
    {
      works_order: self,
      part: part,
      customer: customer,
      operations: operations_with_auto_ops,
      specification: specification,
      special_instructions: special_instructions,
      aerospace_defense: aerospace_defense?,
      anodising_types: anodising_types,
      target_thicknesses: target_thicknesses,
      alloys: alloys
    }
  end

  # Status helpers
  def status
    return 'voided' if voided
    return 'closed' unless is_open
    return 'open' if can_be_released?
    'open'
  end

  def status_badge_class
    case status
    when 'voided'
      'bg-red-100 text-red-800'
    when 'closed'
      'bg-gray-100 text-gray-800'
    when 'open'
      'bg-green-100 text-green-800'
    else
      'bg-gray-100 text-gray-800'
    end
  end

  # Search and filtering
  def self.search(term)
    return all if term.blank?

    term = term.strip.upcase
    where(
      "part_number ILIKE ? OR part_issue ILIKE ? OR part_description ILIKE ? OR CAST(number AS TEXT) ILIKE ?",
      "%#{term}%", "%#{term}%", "%#{term}%", "%#{term}%"
    )
  end

  def self.for_customer(customer)
    joins(:customer_order).where(customer_orders: { customer: customer })
  end

  def self.for_part(part)
    where(part: part)
  end

  def self.with_status(status)
    case status.to_s
    when 'open'
      open
    when 'closed'
      closed
    when 'voided'
      voided
    when 'active'
      active
    else
      all
    end
  end

  # Parsed components of the customer's own reference string (Lufthansa-style),
  # e.g. "CS-Order: 4711 / S/N: AB123". Single source for the regexes used on
  # the CofC PDF (release_notes/pdf) and in customer emails — if the format
  # ever changes, change it here only.
  #   cs_order  -> shown alongside our customer order number
  #   serial_no -> shown alongside our part number
  def parsed_customer_reference
    ref = customer_reference
    return { cs_order: nil, serial_no: nil } if ref.blank?

    {
      cs_order:  ref.match(/CS-?Order[:\s]+([^\s\/]+)/i)&.captures&.first,
      serial_no: ref.match(/(?:S\/N|SerialNo\.)[:\s]+(.+)/i)&.captures&.first&.strip
    }
  end

  # Invoice and delivery information for release notes
  def invoice_customer_name
    customer_name
  end

  def invoice_address
    customer&.contact_address
  end

  def delivery_customer_name
    customer_name
  end

  def delivery_address
    customer&.contact_address
  end

  def get_selected_additional_charges
    return [] if selected_charge_ids.blank?
    AdditionalChargePreset.where(id: selected_charge_ids)
  end

  def get_custom_amount(charge_id)
    custom_amounts&.dig(charge_id.to_s)
  end

  # The additional charges on this WO as the customer will be billed them.
  # Amount and label follow InvoiceItem.create_from_additional_charge exactly
  # (variable -> custom amount, else preset amount; "name - description"), so
  # the order acknowledgement and the eventual invoice cannot disagree. Kept
  # in selected_charge_ids order; zero-amount lines are dropped.
  #
  # carriage: true lines are billed once PER RELEASE NOTE (see
  # Invoice.stage_to_date), so their amount is per delivery, not a total -
  # callers must not add them into an order total.
  #   [{ preset:, label:, amount: BigDecimal, carriage: true/false }]
  def additional_charge_lines
    ids = Array(selected_charge_ids).map(&:to_s).reject(&:blank?).uniq
    return [] if ids.empty?

    presets = AdditionalChargePreset.where(id: ids).index_by { |p| p.id.to_s }
    amounts = custom_amounts || {}
    ids.filter_map do |id|
      preset = presets[id] or next
      raw = if preset.is_variable?
              amounts[id]&.to_f || preset.amount || 0.0
            else
              preset.amount || 0.0
            end
      amount = BigDecimal(raw.to_s).round(2)
      next unless amount.positive?

      label = preset.description.present? ? "#{preset.name} - #{preset.description}" : preset.name
      { preset: preset, label: label, amount: amount, carriage: preset.carriage? }
    end
  end

  # Get available additional charges for this works order
  def available_additional_charges
    AdditionalChargePreset.enabled.ordered
  end

  # Calculate total additional charges amount for a given set of charge IDs
  def calculate_additional_charges_total(charge_ids, custom_amounts = {})
    return 0.0 if charge_ids.blank?

    charges = AdditionalChargePreset.where(id: charge_ids)
    total = 0.0

    charges.each do |charge|
      if charge.is_variable?
        amount = custom_amounts[charge.id.to_s]&.to_f || charge.amount || 0.0
      else
        amount = charge.amount || 0.0
      end

      total += amount
    end

    total.round(2)
  end

  def has_quality_issues?
    release_notes.joins(:external_ncrs).exists?
  end

  private

  def set_defaults
    self.is_open = true if is_open.nil?
    self.voided = false if voided.nil?
    self.quantity_released = 0 if quantity_released.nil?
    self.price_type = 'each' if price_type.blank? # Changed default to 'each'
    self.lot_price = 0.0 if lot_price.nil?
  end

  def set_works_order_number
    sequence = Sequence.find_or_create_by(key: 'works_order_number')
    self.number = sequence.value
    sequence.increment!(:value)
  end

  def set_part_details
    return unless part

    self.part_number = part.part_number
    self.part_issue = part.part_issue
    self.part_description = "#{part.part_number}-#{part.part_issue}" if part_description.blank?
  end

  def validate_quantity_released
    return unless quantity && quantity_released

    if quantity_released > quantity
      errors.add(:quantity_released, "cannot exceed total quantity")
    end

    if quantity_released < 0
      errors.add(:quantity_released, "cannot be negative")
    end
  end

  def validate_each_price_when_required
    if price_type == 'each' && each_price.blank?
      errors.add(:each_price, "is required when price type is 'each'")
    end
  end

  def part_changed?
    part_id_changed?
  end

  # One shape for additional_charge_data whatever wrote it (edit form, bulk
  # JSON, MinimumCharges, console): selected_charge_ids a de-duplicated list
  # of id strings with the form's "" placeholder removed; custom_amounts only
  # for selected ids, numeric, 2dp. A blank amount is DROPPED rather than
  # stored as "" - "".to_f is 0, so a blank box used to bill the charge at
  # £0 on the invoice instead of falling back to the preset amount as the
  # form says it will.
  def normalise_additional_charges
    ids = Array(selected_charge_ids).map(&:to_s).reject(&:blank?).uniq
    raw = custom_amounts.respond_to?(:to_h) ? custom_amounts.to_h : {}
    amounts = raw.each_with_object({}) do |(id, value), out|
      id = id.to_s
      next unless ids.include?(id)
      number = Float(value.to_s.strip, exception: false)
      out[id] = number.round(2) if number && number >= 0
    end
    self.selected_charge_ids = ids
    self.custom_amounts = amounts
  end

  # after_update: is_open tracks fully_released? in BOTH directions. Closing on
  # full release is the obvious half. Reopening matters for rework: a customer
  # sends parts back on the original PO, the WO quantity gets +1, and the WO
  # is under-released again - but it was closed by the earlier release, and a
  # closed WO's process record is read-only (assert_record_open!). For a
  # process group member that read-only'd the whole bar ("PGnn is complete")
  # so the rework batch could never be signed. Reopening on the quantity bump
  # reopens the record; the rework goes on as a new batch.
  #
  # NB attribute_changed? is always false inside after_* callbacks (Rails 5.1+
  # applies changes first), so the old `voided_changed?` guard never fired.
  # Voiding is a separate path (void!/unvoid!) and sync_open_status! leaves a
  # voided WO alone.
  def update_open_status
    return if saved_change_to_voided? # Don't auto-update if manually voided
    sync_open_status!
  end

  # is_open mirrors "parts still to release", unless voided. update_column
  # bypasses callbacks, so refresh the customer-order counts ourselves.
  def sync_open_status!
    return if voided?
    want_open = !fully_released?
    return if is_open? == want_open
    update_column(:is_open, want_open)
    update_customer_order_counts
  end

  def leave_process_group
    process_group.remove_works_order!(self)
  rescue => e
    errors.add(:base, e.message)
    throw :abort
  end

  # The auto-batch half of process groups (see the PROCESS GROUPS section
  # above for the manual half). Eligibility mirrors
  # ProcessGroup#assert_eligible! - anything this pre-filter lets through
  # still goes through assert_eligible! inside add_works_order! /
  # create_for!, so a race (e.g. the sibling's group freezing between the
  # check and the add) raises there and lands in the rescue: logged,
  # swallowed, WO booked in solo.
  def auto_group_with_siblings
    return if process_group_id.present?
    fp = part&.process_fingerprint
    return if fp.blank?

    siblings = customer_order.works_orders
                             .where(voided: false, is_open: true)
                             .where.not(id: id)
                             .includes(:part, :process_group)
                             .select do |wo|
      wo.frozen_operations.blank? &&
        !wo.release_notes.exists? &&
        wo.part&.process_fingerprint == fp
    end
    return if siblings.empty?

    # Prefer an existing unprocessed group on the route; otherwise pair up
    # with the first solo sibling by WO number.
    if (group = siblings.filter_map(&:process_group).uniq.find { |g| !g.membership_locked? && g.process_fingerprint == fp })
      group.add_works_order!(self)
    elsif (solo = siblings.select { |wo| wo.process_group_id.nil? }.min_by { |wo| wo.number.to_i })
      ProcessGroup.create_for!([solo, self])
    end
  rescue => e
    Rails.logger.warn "auto_group: WO#{number} left solo - #{e.message}"
  end

  def next_release_note_number
    sequence = Sequence.find_or_create_by(key: 'release_note_number')
    number = sequence.value
    sequence.increment!(:value)
    number
  end

  # Pricing calculation logic
  def should_calculate_lot_price?
    price_type == 'each' && quantity.present? && each_price.present?
  end

  def calculate_lot_price_from_each_price
    Rails.logger.info "🔢 PRICING: Calculating lot_price from each_price (#{each_price}) × quantity (#{quantity})"
    calculated_price = (quantity * each_price).round(2)
    Rails.logger.info "🔢 PRICING: Calculated lot_price = #{calculated_price}"
    self.lot_price = calculated_price
  end

  def should_update_part_pricing?
    price_type == 'each' && each_price_changed? && each_price.present? && each_price > 0
  end

  def update_part_pricing
    part.update!(each_price: each_price)
  end

  def should_update_part_pricing_on_create?
    price_type == 'each' && each_price.present? && each_price > 0
  end

  def should_sync_part_details?
    part_id_changed? ||
    part_number.blank? ||
    part_issue.blank? ||
    (part && part.part_number != part_number) ||
    (part && part.part_issue != part_issue)
  end

  def set_part_details_from_relationship
    return unless part

    self.part_number = part.part_number
    self.part_issue = part.part_issue
    self.part_description = part.description.presence || "#{part.part_number}-#{part.part_issue}"
  end

  # NEW: Counter cache update methods
  def update_is_fully_released_flag
    new_value = quantity_released >= quantity && !voided
    if is_fully_released != new_value
      update_column(:is_fully_released, new_value)
      # Trigger customer order count update if this changed
      update_customer_order_counts if saved_changes?
      # This WO just became fully released — if it was the last one on the
      # order, tell the buyer the order is ready. Deliberately NOT behind
      # saved_changes? so the release-note path (calculate_quantity_released!
      # -> update_column -> here) also fires.
      notify_buyer_if_order_complete if new_value
    end
  end

  # Send the order-complete email when the whole customer order has just
  # become fully released. CustomerOrder#fully_released? re-queries the WO
  # flags directly, so this doesn't depend on counter caches being current.
  # PDF generation happens inside the mailer, so deliver_later keeps Grover
  # off the request path regardless of queue adapter.
  def notify_buyer_if_order_complete
    co = customer_order
    return unless co&.fully_released?

    CustomerOrderMailer.order_ready(co).deliver_later
  rescue StandardError => e
    # Never let a notification failure break a release.
    Rails.logger.error "Order-complete email enqueue failed for CO #{co&.id}: #{e.message}"
  end

  def saved_change_to_quantity_released_or_voided_or_is_open?
    saved_change_to_quantity_released? || saved_change_to_voided? || saved_change_to_is_open?
  end
end
