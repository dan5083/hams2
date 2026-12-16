# app/models/quote.rb
#
# A quotation raised by HAMS (normally by the AI assistant from a drawing or
# enquiry) and emailed to the enquirer. Replaces the old draft-quote push to
# Xero. Each line is a QuoteItem, normally tied to a Part that was created
# (or found) at quote time with the drawing already attached — so when the
# PO arrives, booking in is a lookup, not a data-entry job.
#
# Status:
#   proposing        — workbench: QuoteProposalJob is running
#   proposed         — workbench: proposal ready for review (or re-run)
#   proposal_failed  — workbench: job errored; proposal_error says why
#   draft            — saved: parts + items exist, nothing sent
#   sent -> won | lost
class Quote < ApplicationRecord
  STATUSES          = %w[proposing proposed proposal_failed draft sent won lost].freeze
  WORKBENCH_STATUSES = %w[proposing proposed proposal_failed].freeze

  # Unset while the assistant is working out who the customer is; required
  # from draft onwards (finalise resolves it from the reviewed form).
  belongs_to :customer, class_name: "Organization", optional: true
  validates :customer, presence: true, unless: :in_workbench?
  belongs_to :created_by, class_name: "User", optional: true
  has_many :quote_items, -> { order(:position) }, dependent: :destroy, inverse_of: :quote
  has_many :parts, through: :quote_items

  validates :number, presence: true, uniqueness: true
  validates :status, inclusion: { in: STATUSES }
  validates :enquirer_email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true

  # ITAR / export-controlled work. The drawings are uploaded to Cloudinary
  # and attached to the parts exactly as usual — what changes is that they
  # are NEVER passed to the assistant. drawing_description is the reviewer's
  # description of what's on them, and is what the model reads instead, so
  # it is required whenever the flag is set.
  validates :drawing_description, presence: { message: "is required for an ITAR quote — describe the drawing(s) for the assistant" }, if: :itar?

  before_validation :assign_next_number, if: :new_record?
  VALIDITY_DAYS = 90
  before_validation -> { self.valid_until ||= Date.current + VALIDITY_DAYS.days }, if: :new_record?

  # Floor under any part's each price (per piece, all treatments summed).
  # Rate card says £1.50; the column default matches. Editable per quote on
  # the workbench. QuoteProposalJob enforces it on the assistant's base
  # figures before the prime uplift; a reviewer typing a lower price by hand
  # is not overridden — the floor is a guard against the area formula, not
  # against people.
  MINIMUM_PER_PIECE_DEFAULT = 1.50.to_d
  validates :minimum_per_piece, numericality: { greater_than_or_equal_to: 0 }
  before_validation -> { self.minimum_per_piece = MINIMUM_PER_PIECE_DEFAULT if minimum_per_piece.nil? }
  before_create -> { self.created_by ||= Current.user }

  scope :recent, -> { order(created_at: :desc) }
  scope :open,   -> { where(status: %w[draft sent]) }

  def in_workbench? = WORKBENCH_STATUSES.include?(status)

  # The ONLY list QuoteProposalJob (and anything else that talks to the
  # model) may read drawings from. `drawings` stays the full list for
  # Cloudinary, the workbench thumbnails, finalise and the email.
  def drawings_for_assistant
    itar? ? [] : Array(drawings)
  end
  def proposing?    = status == "proposing"
  def proposed?     = status == "proposed"

  def proposal_questions = Array(proposal&.dig("questions"))
  def proposal_parts     = Array(proposal&.dig("parts"))
  def proposal_lines     = Array(proposal&.dig("lines"))
  def proposal_prime     = proposal&.dig("end_user_prime").presence
  def prime_uplift       = proposal&.dig("prime_uplift").to_f

  # What the reviewer told the assistant on the workbench: ONE free-text
  # note, kept in answers["info"] and sent in full on every re-run. Quotes
  # from before that change have per-question answers; fold them into text.
  def reviewer_info
    a = answers || {}
    return a["info"].to_s if a.key?("info")
    a.map { |k, v| "#{k}: #{v}" }.join("\n")
  end

  # The route a proposal part will get, for the workbench card: the
  # operation library's output for its treatments (the part form's own path,
  # Part.route_operations_for), or the existing part's current route.
  # [{ "id", "name", "text" }], or nil if the treatments don't generate.
  def proposal_route(part)
    existing = part["existing_part_id"].present? ? Part.find_by(id: part["existing_part_id"]) : nil
    ops = if existing
      existing.get_operations_with_auto_ops
    else
      Part.route_operations_for(treatments: part["treatments"], aerospace_defense: part["aerospace_defense"],
                                extra: part["operation_selection_extra"] || {})
    end
    Part.compact_operations(ops)
  rescue StandardError => e
    Rails.logger.warn "Quote#proposal_route (#{display_name}, #{part['part_number']}): #{e.class}: #{e.message}"
    nil
  end

  def self.next_number
    Sequence.next_value("quote_number")
  end

  def display_name
    "QT#{number}"
  end

  def total_ex_tax
    quote_items.sum { |i| i.line_total }
  end

  # What the customer sees. The saved quote_items keep the breakdown for us
  # (one per treatment, one for masking); the customer gets ONE row per part
  # with those per-piece amounts summed into a single each price — the same
  # figure saved as the part's each_price. Price breaks (same part, different
  # quantity) stay separate rows; the MOC and any other part-less line is its
  # own row. Order follows the items' positions.
  CustomerLine = Struct.new(:part, :description, :quantity, :unit_amount, :items, keyword_init: true) do
    def line_total = unit_amount * quantity
    def combined?  = items.size > 1 || rows.size > 1

    # One row per treatment: [{ description:, unit_amount: }]. From the items'
    # saved breakdown when they have one, else one row per item (older
    # quotes). The part number the model used to prefix every description
    # ("2250-4000 — Hard anodise…") is stripped — the Part column shows it.
    def rows
      @rows ||= items.flat_map do |i|
        bd = i.breakdown_rows
        bd.any? ? bd.map { |c| { description: strip_pn(c["description"]), unit_amount: c["unit_amount"].to_d } }
                : [{ description: strip_pn(i.description), unit_amount: i.unit_amount.to_d }]
      end
    end

    # Reviewer may have overtyped the unit price on the workbench; show the gap.
    def adjustment = unit_amount.to_d - rows.sum { |r| r[:unit_amount] }

    # What the customer reads (PDF, email, workbench preview): the line
    # description as saved — material, treatments, masking, lead time — with
    # any leading part number stripped, since the Part column shows it.
    def customer_description
      items.map { |i| strip_pn(i.description) }.reject(&:blank?).join("\n")
    end

    private

    def strip_pn(text)
      t = text.to_s.strip
      pn = part&.part_number.to_s
      t = t.sub(/\A#{Regexp.escape(pn)}(-\w+)?\s*[—–-]\s*/, "") if pn.present?
      t
    end
  end

  def customer_lines
    # In memory when the items are already loaded or the quote is an unsaved
    # preview (QuoteService.preview) — so grouping is by part OBJECT, which
    # also works for a part that doesn't exist yet.
    list = (new_record? || quote_items.loaded?) ? quote_items.to_a : quote_items.includes(:part).to_a
    list.sort_by { |i| i.position.to_i }
        .group_by { |i| i.part ? [i.part, i.quantity] : [nil, i.object_id] }
        .map do |_, items|
      CustomerLine.new(
        part:        items.first.part,
        description: items.map { |i| i.description.to_s.strip }.join("\n"),
        quantity:    items.first.quantity,
        unit_amount: items.sum(&:unit_amount),
        items:       items
      )
    end
  end

  def sent?  = status == "sent"
  def draft? = status == "draft"

  # Saved quotes can be edited by hand at any stage (draft, sent, won, lost)
  # — QuoteService.edit!, no assistant. Workbench quotes are edited on the
  # workbench instead.
  def editable? = !in_workbench?

  # Hand-edited after it went out — the customer has the old figures.
  def edited_since_sent? = sent_at.present? && edited_at.present? && edited_at > sent_at

  # The each price a part was quoted at: the sum of its per-piece lines at
  # the FIRST quantity break (lowest position). Price breaks are separate
  # rows for the same part — summing across them would double count.
  def quoted_each_price(part)
    items = quote_items.select { |i| i.part_id == part.id }
    return nil if items.empty?
    first_qty = items.min_by(&:position).quantity
    items.select { |i| i.quantity == first_qty }.sum { |i| i.unit_amount.to_d }
  end

  def can_send?
    enquirer_email.present? && quote_items.any?
  end

  # Drawings to go out with the quote: every previewable file on every part
  # on the quote, de-duplicated by Cloudinary id. [{ part:, index: }]
  def attachable_part_files
    seen = {}
    quote_items.includes(:part).filter_map do |item|
      part = item.part
      next unless part
      part.files.each_index.filter_map do |i|
        id = part.files[i]["cloudinary_public_id"]
        next if id.blank? || seen[id]
        seen[id] = true
        { part: part, index: i }
      end
    end.flatten
  end

  private

  def assign_next_number
    self.number ||= self.class.next_number
  end
end
