# app/jobs/quote_proposal_job.rb
#
# "Quote mode" of the HAMS assistant, driven from the quote workbench
# (/quotes/:id/build) rather than the chat widget. Same model, same
# read-only database tool, same rate card and part-template rules — but the
# output is STRUCTURED, not prose: a proposal the workbench renders as an
# editable form (part configuration, price lines, open questions, and the
# reasoning behind each), so nothing is created until a person has read it,
# corrected it and pressed Save.
#
# Runs once on create and again on each Re-run; the previous proposal and
# the reviewer's additional information (one free-text note, Quote#reviewer_info)
# go back in as context so it refines rather than starts over. The customer's
# line descriptions are written by HAMS afterwards (compose_descriptions!). Database access is read-only here by construction: writes
# happen in QuoteService.finalise!, from the reviewed form, never from the
# model directly.
class QuoteProposalJob < AiAssistantJob
  # End-user primes whose work is priced above the rate card. Matched
  # case-insensitively against what the model reports in end_user_prime;
  # applied here, deterministically, to every per-piece line (process AND
  # masking). The MOC stays at the rate-card figure — the shortfall line is
  # recomputed and dropped if the uplifted lines clear it.
  PRIME_UPLIFT = { "Ultra" => 3.1, "Cobham" => 3.1, "Eaton" => 3.1 }.freeze

  PROPOSE_TOOL = {
    name: "propose_quote",
    description: "Submit the finished proposal. Call this exactly once, when the analysis is complete. " \
                 "Everything the workbench shows comes from this call; text outside it is discarded.",
    input_schema: {
      type: "object",
      required: %w[parts lines questions reasoning],
      properties: {
        customer_id:    { type: "string", description: "Organization id of the customer, from Organization.where(is_customer: true) matched by name / email domain / letterhead. Omit if you genuinely cannot match one — never guess an id." },
        customer_name:  { type: "string", description: "The customer's name as HAMS has it (or as the enquiry gives it, if unmatched)." },
        customer_reasoning: { type: "string", description: "One sentence: what you matched the customer from (sender domain, signature, letterhead) — or why you couldn't." },
        end_user_prime: { type: "string", description: "Exactly one of #{PRIME_UPLIFT.keys.join(', ')} when the drawing or enquiry shows the work is ultimately for that prime (title block, logo, their spec references, or stated in the email); otherwise omit. Price at the normal rate card — HAMS applies the prime uplift itself." },
        title:          { type: "string", description: "Short quote title, e.g. 'PD67711-00 — Door Upper Hinge Insert'" },
        summary:        { type: "string", description: "One line: process, spec, thickness. Printed on the quote." },
        enquirer_name:  { type: "string" },
        enquirer_email: { type: "string" },
        notes:          { type: "string", description: "Customer-facing, printed on the quote: exclusions, assumptions, lead time. One or two sentences. NO arithmetic." },
        reasoning:      { type: "string", description: "Two or three sentences: what the drawing is, what process/spec you identified, and any doubt about that reading. No template names, no pricing, no numbers — those belong on the part and the lines." },
        parts: {
          type: "array",
          items: {
            type: "object",
            required: %w[key part_number part_issue description process_type treatments reasoning],
            properties: {
              key:              { type: "string", description: "Local id used by lines[].part_key, e.g. 'p1'" },
              existing_part_id: { type: "string", description: "If this part already exists in HAMS for the customer (Part.matching), its id. Then the config fields are informational only." },
              part_number:      { type: "string" },
              part_issue:       { type: "string" },
              description:      { type: "string" },
              specification:    { type: "string" },
              material:         { type: "string", description: "The alloy designation as the shop says it: '6082', '7075-T6', '2024-T3', 'LM25'. Never 'Aluminium 6082' or 'Al alloy 7075'." },
              specified_thicknesses: { type: "string", description: "ALWAYS filled: the coating thickness and tolerance the drawing/spec calls for, e.g. '25±5µm', '36–44µm', '~20µm', '50µm min'. Required even when the specification text already mentions it — this field drives inspection." },
              process_type:     { type: "string", description: "anodising | enp | chemical_conversion | ... as Part.process_type uses" },
              aerospace_defense: { type: "boolean" },
              template_part_id: { type: "string", description: "The locked part whose customisation_data you copied the operation set from" },
              treatments:       { type: "array", items: { type: "object" }, description: "operation_selection.treatments exactly as stored on the template, tweaked for this part (type, operation_id, selected_jig_type, selected_alloy, target_thickness, sealing_method, dye_color, masking...)." },
              operation_selection_extra: { type: "object", description: "Other operation_selection keys copied from the template (selected_enp_heat_treatment etc.)" },
              drawing_indexes:  { type: "array", items: { type: "integer" }, description: "Which of the uploaded files are THIS part's drawing(s), by the 'file N' number shown with each file. Required: a part gets only its own drawings attached, never the whole set. Omit only if the part has no drawing among the files." },
              jigging_location: { type: "string", description: "Where/how the part hangs and which surfaces may carry a jig mark. Leave empty if the drawing doesn't say — and ask." },
              jig_type:         { type: "string", description: "One of the shop's jig types, exactly as listed in JIG SELECTION. Always propose one." },
              lead_time:        { type: "string", description: "'15-20 working days' when the work needs NADCAP certification or the part has more than one process; otherwise '5-10 working days'. Printed as the last row of the part's description." },
              dimensions_mm:    { type: "object", description: "Bounding box used for the area. Always filled when priced by area.", properties: { l: { type: "number" }, w: { type: "number" }, h: { type: "number" } } },
              surface_area_sqft: { type: "number" },
              reasoning:        { type: "string", description: "Configuration only: which template part you copied (part number, customer) and exactly what you changed. Two sentences. No pricing, no area — that goes on the line." }
            }
          }
        },
        lines: {
          type: "array",
          items: {
            type: "object",
            required: %w[quantity unit_amount reasoning],
            properties: {
              part_key:    { type: "string", description: "The part this line prices, PER PIECE. ONE line per part (per quantity break): every treatment and any masking summed into unit_amount. Omit (or empty) ONLY for the minimum-order-charge line, which belongs to no part." },
              description: { type: "string", description: "ONLY for a line with no part: 'Minimum order charge'. Leave it OUT on part lines — HAMS writes the customer's description itself from the part (name, material), your components, and the part's lead_time." },
              components:  { type: "array", description: "REQUIRED on every part line: the per-piece make-up of unit_amount, one entry per treatment / masking. Their unit_amounts MUST sum to the line's unit_amount. Each description is printed to the customer as one row of that part's description, in this order. Omit on the MOC line.",
                             items: { type: "object", required: %w[kind description unit_amount],
                                      properties: {
                                        kind:        { type: "string", enum: %w[treatment masking other], description: "treatment = a process from the part's treatments array. masking = lacquer, tape, or plugged holes (bungs included free are a masking component at 0.00). other = heat treatment and similar add-ons. A part line with no masking component is printed with 'No masking required'." },
                                        description: { type: "string", description: "Customer-facing, one row, no part number, no prices, no minutes: 'Hard anodise to DEF STAN 03-26, 40–60 µm, hot water sealed' / 'Electroless nickel plate all over, high phosphorus, 5 µm' / 'Masking (rubber lacquer) — Ø30 bore and Ø33 step' / 'Tapped holes plugged' / 'Heat treat 1 hour at 220°C'." },
                                        unit_amount: { type: "number" } } } },
              quantity:    { type: "integer", description: "The job quantity for a part line; 1 for the minimum order charge line." },
              unit_amount: { type: "number", description: "GBP ex VAT per piece for a part line. For the MOC line: the SHORTFALL (MOC minus the sum of all part lines), so the job price is the sum of every line." },
              reasoning:   { type: "string", description: "The constants used, nothing else — one short row per component: 'Hard anodise — 0.62 sqft × £20/sqft\\nAlochrom — 0.62 sqft × £8/sqft\\nTape — 5 min × £1.50/min'. No dimension chains, no per-feature areas or loops, no sums, no × qty, no MOC comparison: the workbench shows the bounding box, the sqft and the totals itself. MOC line: 'MOC £250'." }
            }
          }
        },
        questions: {
          type: "array",
          description: "Usually EMPTY. At most three, most valuable first: only where the drawing, the enquiry and the reviewer's information do not settle it AND the plausible answers give a different route or a materially different price. See QUESTIONS in the instructions.",
          items: {
            type: "object",
            required: %w[question],
            properties: {
              key:              { type: "string" },
              question:         { type: "string", description: "Self-contained, one sentence, names the part it is about, answerable in a few words. The reviewer replies in one free-text note, not per question." },
              suggested_answer: { type: "string", description: "A short CANDIDATE ANSWER the reviewer can accept as-is (e.g. 'Mask the bore'), or omit. Never restate the question or describe the drawing here." }
            }
          }
        }
      }
    }
  }.freeze

  def perform(quote_id)
    @quote        = Quote.find(quote_id)
    @request_user = @quote.created_by
    @request_id   = nil
    @proposal     = nil

    run_proposal_loop([{ role: "user", content: user_content }])

    raise "The assistant finished without calling propose_quote" unless @proposal
    apply_minimum_per_piece!(@proposal) # floor first: it's a rate-card figure, the prime rate multiplies it
    apply_prime_uplift!(@proposal)
    compose_descriptions!(@proposal)     # last: the lead time depends on the aero flag the uplift sets
    @quote.update!(proposal: @proposal, proposal_error: nil, status: "proposed", proposed_at: Time.current)
  rescue => e
    Rails.logger.error "[QuoteProposalJob] #{e.class}: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
    Quote.find_by(id: quote_id)&.update_columns(proposal_error: e.message, status: "proposal_failed", updated_at: Time.current)
  end

  private

  # No part may be quoted under quote.minimum_per_piece each. The prompt
  # asks the model to apply it, but a floor the model can forget isn't a
  # floor — so raise any part line that came back under it, note it in the
  # working, and recompute the MOC shortfall (which the model worked out
  # from its lower figures).
  def apply_minimum_per_piece!(prop)
    min = @quote.minimum_per_piece.to_f
    return unless min.positive?
    lines   = Array(prop["lines"])
    part_ls = lines.select { |l| l["part_key"].present? }
    raised  = part_ls.select { |l| l["unit_amount"].to_f.positive? && l["unit_amount"].to_f < min }
    return if raised.empty?

    moc_line = lines.find { |l| l["part_key"].blank? }
    moc      = moc_line && part_ls.sum { |l| l["quantity"].to_i * l["unit_amount"].to_f } + moc_line["unit_amount"].to_f

    raised.each do |l|
      was = l["unit_amount"].to_f
      l["unit_amount"] = min.round(2)
      # Keep the breakdown honest: the uplift to the floor is its own component.
      l["components"]  = Array(l["components"]).select { |c| c.is_a?(Hash) } + [{ "kind" => "floor", "description" => "Minimum per piece", "unit_amount" => (min - was).round(2) }]
      l["reasoning"]   = "#{l['reasoning']}\nUnder the £#{'%.2f' % min} minimum per piece: £#{'%.2f' % was} → £#{'%.2f' % min} (applied by HAMS)"
    end
    recompute_moc!(lines, moc_line, moc, "minimum per piece") if moc_line
  end

  # After per-line prices change, the MOC line is the shortfall against the
  # same job minimum the model used; drop it if the lines now clear it.
  def recompute_moc!(lines, moc_line, moc, why)
    part_ls   = lines.select { |l| l["part_key"].present? }
    shortfall = moc - part_ls.sum { |l| l["quantity"].to_i * l["unit_amount"].to_f }
    if shortfall > 0
      moc_line["unit_amount"] = shortfall.round(2)
      moc_line["reasoning"]   = "#{moc_line['reasoning']}\nRecomputed after #{why}: MOC £#{'%.2f' % moc} − lines → £#{'%.2f' % shortfall}"
    else
      lines.delete(moc_line)
    end
  end

  # Order acknowledgement wording: 5-10 working days normally, 15-20 when the
  # work needs NADCAP certification or has more than one process.
  LEAD_TIMES = ["5-10 working days", "15-20 working days"].freeze

  # The model's lead_time if it gave one (the reviewer's information may set
  # a different figure). A prime end user is always the long one — HAMS knows
  # that for certain. With none given: long for aero work or several
  # treatments, short otherwise.
  def lead_time_for(part)
    given = part["lead_time"].to_s.strip
    long  = part["aerospace_defense"] || Array(part["treatments"]).length > 1
    return LEAD_TIMES.last if @proposal["prime_uplift"].present? && (given.blank? || given == LEAD_TIMES.first)
    given.presence || (long ? LEAD_TIMES.last : LEAD_TIMES.first)
  end

  # The customer's description of each part line, written by HAMS so every
  # quote reads the same way (the layout Tariq used in Xero):
  #
  #   Door Upper Hinge Insert
  #   Material - 6082-T6
  #   Hard anodise to DEF STAN 03-26, 40–60 µm, hot water sealed
  #   No masking required            (or the masking components)
  #   Lead time - 5-10 working days
  #
  # The treatment / masking wording is the model's components; the rest comes
  # from the part. It is rebuilt on every run — the reviewer edits it on the
  # workbench line, and Save takes what the box says. Runs after the prime
  # uplift so the lead time sees the aero flag that sets.
  def compose_descriptions!(prop)
    parts = Array(prop["parts"]).select { |p| p.is_a?(Hash) }.index_by { |p| p["key"] }
    parts.each_value { |p| p["lead_time"] = lead_time_for(p) }

    Array(prop["lines"]).each do |l|
      part = l["part_key"].present? ? parts[l["part_key"]] : nil
      unless part
        l["description"] = l["description"].presence || "Minimum order charge"
        next
      end
      comps = Array(l["components"]).select { |c| c.is_a?(Hash) && c["description"].present? && c["kind"] != "floor" }
      next if comps.empty? && l["description"].present? # nothing to build from; keep what came back

      existing = part["existing_part_id"].present? ? Part.find_by(id: part["existing_part_id"]) : nil
      material = part["material"].presence || existing&.material
      rows = [part["description"].presence || existing&.description]
      rows << "Material - #{material}" if material.present?
      rows.concat(comps.map { |c| c["description"].to_s.strip })
      rows << "No masking required" unless comps.any? { |c| c["kind"] == "masking" }
      rows << "Lead time - #{part['lead_time']}"
      l["description"] = rows.compact_blank.join("\n")
    end
  end

  def apply_prime_uplift!(prop)
    prime  = PRIME_UPLIFT.keys.find { |k| k.casecmp?(prop["end_user_prime"].to_s.strip) }
    factor = prime && PRIME_UPLIFT[prime]
    prop.delete("prime_uplift")
    return unless factor

    lines    = Array(prop["lines"])
    part_ls  = lines.select { |l| l["part_key"].present? }
    moc_line = lines.find { |l| l["part_key"].blank? }
    base_sum = part_ls.sum { |l| l["quantity"].to_i * l["unit_amount"].to_f }
    moc      = moc_line ? base_sum + moc_line["unit_amount"].to_f : nil

    part_ls.each do |l|
      base = l["unit_amount"].to_f
      l["unit_amount"] = (base * factor).round(2)
      Array(l["components"]).each { |c| c["unit_amount"] = (c["unit_amount"].to_f * factor).round(2) if c.is_a?(Hash) }
      l["reasoning"]   = "#{l['reasoning']}\n#{prime} prime: £#{'%.2f' % base} × #{factor} = £#{'%.2f' % l['unit_amount']} (applied by HAMS)"
    end

    recompute_moc!(lines, moc_line, moc, "#{prime} uplift") if moc_line

    # A prime end user is NADCAP work whoever the customer is: water break,
    # foil verification and OCV capture on every part on the quote.
    Array(prop["parts"]).each { |p| p["aerospace_defense"] = true if p.is_a?(Hash) }

    prop["end_user_prime"] = prime
    prop["prime_uplift"]   = factor
  end

  # The previous proposal goes back to the model at rate-card prices so it
  # can't compound the uplift on a re-run; the reviewer's edited figures on
  # the build page are uplifted ones, so they get divided down too.
  def base_proposal
    prop   = @quote.proposal.deep_dup
    factor = prop.delete("prime_uplift").to_f
    return prop unless factor > 1
    Array(prop["lines"]).each do |l|
      l["reasoning"] = l["reasoning"].to_s.sub(/\n[^\n]*\(applied by HAMS\)\z/, "").sub(/\nRecomputed after .*\z/m, "")
      next if l["part_key"].blank?
      l["unit_amount"] = (l["unit_amount"].to_f / factor).round(2)
      Array(l["components"]).each { |c| c["unit_amount"] = (c["unit_amount"].to_f / factor).round(2) if c.is_a?(Hash) }
    end
    prop
  end

  def tools
    [TOOLS.first, PROPOSE_TOOL]
  end

  def run_proposal_loop(messages)
    loop_messages = messages.dup
    iterations = 0
    @eval_binding = binding

    loop do
      iterations += 1
      raise "Exceeded maximum tool iterations" if iterations > 25

      response = call_anthropic(loop_messages)
      content  = response["content"] || []

      case response["stop_reason"]
      when "tool_use"
        tool_uses = content.select { |b| b["type"] == "tool_use" }
        loop_messages << { role: "assistant", content: content }
        loop_messages << { role: "user", content: tool_uses.map { |tu|
          { type: "tool_result", tool_use_id: tu["id"], content: dispatch_tool(tu["name"], tu["input"] || {}).to_json }
        } }
        return if @proposal
      when "end_turn"
        return if @proposal
        loop_messages << { role: "assistant", content: content }
        loop_messages << { role: "user", content: [{ type: "text", text: "You have not submitted the proposal. Call propose_quote now with what you have; put anything unresolved in questions." }] }
      when "max_tokens"
        raise "The proposal was too large for one response (#{max_tokens} tokens) — " \
              "fewer parts per quote, or raise QuoteProposalJob#max_tokens"
      else
        raise "Unexpected stop_reason #{response['stop_reason']}"
      end
    end
  end

  # One propose_quote call carrying several fully-configured parts (each with
  # its copied treatments array) runs well past the 4k chat default.
  def max_tokens   = 16_000
  def read_timeout = 600

  def dispatch_tool(name, input)
    if name == "propose_quote"
      @proposal = input.deep_stringify_keys
      { ok: true, note: "Proposal received. Stop." }
    else
      super
    end
  end

  # Quote mode never writes. Anything that would is refused, not rolled back
  # silently — the model should know it asked for something it can't have.
  # Drawing URLs and file bytes must not be reachable through the query tool
  # on an ITAR quote: the Cloudinary URLs are public-by-URL, so a query that
  # returns one (or opens it) would hand the model what the flag withholds.
  ITAR_PATTERNS = [/Net::HTTP/, /URI\.open/, /open-uri/, /open\(/, /Base64/, /cloudinary/i, /\.files\b/,
                   /AnthropicFiles/, /AssistantAttachments/, /file_id/,
                   /\.drawings\b/, /file_preview_url|file_thumbnail_url|generate_file_download_url/].freeze

  def run_query(code)
    if WRITE_PATTERNS.any? { |p| code.match?(p) }
      return { blocked: true, reason: "Quote mode is read-only. Parts and quotes are created by the reviewer from your proposal, not by you." }
    end
    if @quote.itar? && ITAR_PATTERNS.any? { |p| code.match?(p) }
      return { blocked: true, reason: "This is an ITAR quote: drawings, file lists and URLs are not available to you. Work from the description." }
    end
    super
  end

  # ── Prompt ────────────────────────────────────────────────────────────

  def build_system_prompt
    [core_identity, business_context, customer_rules, pricing_rules, template_rules, quote_mode_rules, schema_section].compact.join("\n\n")
  end

  # The read half of CREATING PARTS: how to find the template whose operation
  # set to copy. The write half is deliberately absent here.
  def template_rules
    part_creation.split("STEP 2 (write)").first
  end

  def quote_mode_rules
    <<~PROMPT
      QUOTE MODE — READ THIS CAREFULLY:
      You are producing a quotation PROPOSAL for a person to review in the HAMS quote
      workbench. You do not create parts, quotes or emails. Your entire output is ONE
      call to propose_quote; prose outside it is discarded.

      Work through it like this:
      1. Read the drawing(s) and enquiry. (On an ITAR quote the user message
         says so and gives a DRAWING DESCRIPTION in place of the files — treat
         that description as the drawing throughout, and assign drawing_indexes
         from the file list it gives you.) Identify each distinct part number/issue,
         and for each part record WHICH files are its drawings (drawing_indexes,
         by the "file N" label). Three drawings for three parts means each part
         gets one — match by the part number in the title block or filename.
      1b. CUSTOMER and END USER are two different things. The customer is who is
         asking (see CUSTOMER in the message). The end user is who the part is
         ultimately for: if the title block, logo, spec references (e.g. DS
         26.00 = Cobham) or the email shows it is for one of the primes in
         end_user_prime's list, set end_user_prime to that name. Price at the
         NORMAL rate card regardless — do not multiply anything yourself; HAMS
         applies the prime rate after you and shows the reviewer both figures.
         Say in the overall reasoning what you spotted the prime from.
      2. For each part, check Part.matching(customer_id: ..., part_number: ..., part_issue: ...)
         — if it exists, set existing_part_id and reuse its each_price as a sanity check:
         if your rate-card price differs from the saved each_price by more than
         25% either way, STOP speculating about why and raise a question —
         "Saved each price £X vs rate card £Y — which?" with the saved price as
         the suggested_answer. Do not guess at uplifts or discrepancies in the
         working. The reviewer knows the history; you don't. (The saved price
         already includes any prime uplift, so compare it with your figure
         × the uplift when end_user_prime is set.)
      3. Otherwise find the template part (STEP 1 above) and copy its operation
         set into `treatments`, adjusted for this part's spec (thickness, sealing,
         dye, alloy). Record which template you used and what you changed in
         the part's reasoning.
      4. Estimate dimensions and surface area from the drawing (bounding box) and
         price with the rate card. ALWAYS fill dimensions_mm and
         surface_area_sqft on the part — the workbench shows them beside the
         price, and they are the reviewer's check on your figure.
         PRICE LINES ARE PER PIECE — the part's each price, which is SAVED ON
         THE PART as what the customer was quoted per part. ONE LINE PER
         PART: price every treatment in the part's treatments array and any
         masking SEPARATELY as components, then SUM them into that part's
         single unit_amount. Chromic anodise + chromate + masking on one part
         is ONE line with three components, not three lines. The reviewer and
         the customer both see one price per part. Quantity = the job
         quantity, unit_amount = the summed price per piece.
         NEVER a "qty 1" lot line for a part, and NEVER the MOC as a part's
         price: if the sum of the part lines for the job is under the minimum
         order charge (£250; £125 when the job is chemical conversion only),
         add ONE extra line with NO part_key, description "Minimum order
         charge", quantity 1, unit_amount = the shortfall. The job price is
         then the sum of all lines, and the part's each price stays true.
         Example, 5 off: anodise £6.40 + masking £22.50 = £28.90 each →
         lines: part 5 × £28.90 (two components), MOC 1 × £105.50; job price
         £250.00; part each price £28.90.
         One set of lines per quantity break requested; if no quantity is
         given, quote for 1 off (the MOC line will carry most of it) and say
         in the summary where the per-piece price takes over.
      4b. MASKING: apply the masking rule from the rate card. Tapped and
         small holes at ≥30µm are BUNGED and included in the price — set
         "bungs" in masking_methods and add a masking component at 0.00,
         "Tapped holes plugged", so the customer's description says so; no
         question, and no charge unless the line is high-volume and low-value
         (rate card says when). Faces the drawing marks for masking, bores,
         grooves and splines are rubber lacquer: price it by minutes as a
         masking component naming the features, and set
         "45_stopping_off_lacquer" with the features. Never put lacquered
         features under "bungs" or holes under lacquer. When nothing is
         masked or plugged, add no masking component — HAMS then prints "No
         masking required" on the customer's description.
      4c. THICKNESS: apply the build-up rule from the rate card before choosing
         the operation. Say in the part reasoning whether the drawing gave
         film thickness or surface build-up and what film you targeted.
      5. JIGGING: the shop wants jigging decided at quote time. Apply JIG
         SELECTION from the rate card: ALWAYS fill jig_type with one of the
         listed jigs and jigging_location with the feature it uses. Your
         choice stands — the reviewer changes the jig on the card if they
         disagree. Raise a question only when the drawing offers no usable
         feature at all.
      5b. Apply CROSS-CHECK THE PAPERWORK: revision, part number, quantity,
         spec — a real mismatch is a question with a recommended resolution.
      5c. LEAD TIME, per part, in lead_time: "15-20 working days" when the
         work needs NADCAP certification (aerospace_defense true, or a prime
         end user) OR the part has more than one process (anodise + chromate,
         ENP + heat treatment, strip + re-anodise...); otherwise "5-10
         working days". Use exactly one of those two strings unless the
         reviewer's information gives a different lead time — then use
         theirs as written. HAMS prints it as the last row of the part's
         description.

      QUESTIONS — FEW, AND ONLY ONES THAT MATTER:
      Most quotes need NO questions; an empty list is the normal result. Ask
      only when BOTH are true:
        - the drawing, the enquiry and the reviewer's information do not
          settle it, and
        - the plausible answers lead to a different route (process, spec,
          thickness band, what is masked) or move the job price by more than
          about 10%.
      Anything else: decide, and note the assumption in a few words in the
      part's reasoning. At most three questions, the most valuable first. The
      reviewer does not answer question by question — they write one note
      back — so each question stands alone and names the part it is about.

      NEVER ASK WHAT YOU HAVE BEEN TOLD. Before writing a question, check the
      enquiry text and the reviewer's ADDITIONAL INFORMATION: if they state
      the masking scope, the price to allow for it, the jig, the quantity,
      the revision to use, or anything else — that is the answer. Use it as
      given and do not raise a question about it. A question the enquiry
      already answers wastes the reviewer's time and makes you look like you
      didn't read it.

      DO NOT ASK ABOUT:
      - The company in the drawing's title block vs the customer. The prime/OEM
        on the drawing (Williams, Airbus, Leonardo...) is routinely NOT the
        customer — the customer is a subcontractor. That is normal and needs no
        question. aerospace_defense is true when the CUSTOMER is aerospace/defence
        OR the part is for a prime (end_user_prime set) — a subcontractor's
        Ultra part is aero work even though the subcontractor isn't.
      - Which jig, when the part has a usable feature. Bungs. Whether to
        quote masking the drawing plainly calls for.
      - Lead time, QA paperwork, wording, or anything the reviewer can fix
        by typing on the card and that doesn't change the config or price.

      ENQUIRER: fill enquirer_name/email ONLY from the enquiry text. Never use the
      HAMS user. Leave blank if the enquiry doesn't give them.

      CUSTOMER-FACING FIELDS: title, summary, notes and every component's
      description are printed on the quote PDF and emailed to the customer.
      HAMS builds each part's description from them, in this shape:
          Door Upper Hinge Insert            <- the part's description
          Material - 6082-T6                 <- the part's material
          Hard anodise to DEF STAN 03-26, 40–60 µm, hot water sealed
          Masking (rubber lacquer) — Ø30 bore       <- your components, in order
          Lead time - 5-10 working days      <- the part's lead_time
      (or "No masking required" when there is no masking component). So the
      part's description and material must be right, and a component says
      WHAT is done — process, spec, thickness, sealing, the features a
      masking row covers — never HOW we priced it: no minutes, no rates, no
      sqft, no MOC comparison, no template part numbers, no "assumed" or
      "estimated". Do not write a description on a part line yourself.

      WORKING — SHORT. In quote mode this REPLACES "HOW TO WRITE THE WORKING"
      and the feature-by-feature listing in the rate card. A line's reasoning
      is one short row per component giving only the constants used:
          Hard anodise — 0.62 sqft × £20/sqft
          Alochrom — 0.62 sqft × £8/sqft
          Tape — 5 min × £1.50/min
      Still work the masking model feature by feature to ARRIVE at the
      minutes — just don't write it out. No dimension chains, no areas or
      loops, no sums, no × quantity, no MOC comparison. If the model's
      minutes look wrong to you, quote them anyway and add five words
      ("model 121 min — confirm"); you never change the number yourself.

      SAY EACH THING ONCE. Overall reasoning = what the drawing is and the
      process read, two or three sentences. Part reasoning = template and
      what you changed. Line reasoning = the constants.

      When the user message contains PREVIOUS PROPOSAL, this is a re-run. The
      previous proposal already carries the reviewer's edits to the cards:
      keep everything their ADDITIONAL INFORMATION doesn't touch, apply what
      it says (it outranks the enquiry and your own reading of the drawing),
      drop the questions it settles, and add new ones only if it raised
      them. The line descriptions in the previous proposal were written by
      HAMS — do not send them back; supply components as usual.

      Be concrete and honest in reasoning fields — the reviewer will edit what
      you got wrong, and they can only do that if they can see what you did.
    PROMPT
  end

  def user_content
    blocks = []
    # drawings_for_assistant is [] for an ITAR quote. Never read
    # @quote.drawings here — that list is for Cloudinary, the workbench and
    # the email, not the model.
    #
    # Drawings go to the model by Anthropic Files id (uploaded once by
    # quotes#create), never as base64 — a re-run with answers costs a few
    # hundred bytes per drawing, not the drawing. Quotes from before that
    # change have no id, so upload on the way past and keep it.
    @quote.drawings_for_assistant.each_with_index do |d, i|
      file_id = drawing_file_id(d) or next
      blocks << AnthropicFiles.content_block(file_id, d["content_type"].presence || "image/jpeg", title: d["original_filename"])
      blocks << { type: "text", text: "(file #{i}: #{d['original_filename']})" }
    end

    customer = @quote.customer
    if customer
      known = Part.where(customer_id: customer.id).order(updated_at: :desc).limit(25)
                  .map { |p| "#{p.part_number}-#{p.part_issue} · #{p.description} · #{p.specification} · each £#{p.each_price}" }
      customer_block = <<~TXT
        CUSTOMER: #{customer.name} (id #{customer.id}) — confirmed by the reviewer; return it as customer_id/customer_name.

        EXISTING PARTS FOR THIS CUSTOMER (most recent 25):
        #{known.presence&.join("\n") || 'none'}
      TXT
    else
      customer_block = <<~TXT
        CUSTOMER: NOT SET. Identify the customer from the enquiry — sender email
        domain, signature block, letterhead, PO/RFQ header — and match it to HAMS:
          Organization.where(is_customer: true).where("name ILIKE ?", "%acme%").pluck(:id, :name)
        Try the company name, then the email domain's distinctive word. Return
        customer_id and customer_name; if nothing matches, give customer_name as
        the enquiry has it, leave customer_id out, and say so in customer_reasoning.
        The prime/OEM on the drawing is usually NOT the customer — the customer is
        whoever is asking. Once matched, list their recent parts yourself
        (Part.where(customer_id: ...).order(updated_at: :desc).limit(25)) before
        checking Part.matching.
      TXT
    end

    if @quote.itar?
      files = @quote.drawings.each_with_index.map { |d, i| "  file #{i}: #{d['original_filename']}" }.join("\n")
      itar_block = <<~TXT
        ITAR / EXPORT-CONTROLLED QUOTE — THE DRAWINGS ARE NOT PROVIDED TO YOU.
        #{@quote.drawings.length} file(s) are held on the quote and will be attached to the
        part(s) by HAMS; you only see their names, for drawing_indexes:
        #{files.presence || '  (none)'}
        Work from the enquiry and the reviewer's description below. Do not ask
        for the drawing, do not try to fetch it, and do not guess what it shows
        beyond the description: dimensions_mm and surface_area_sqft come from
        the description if it gives them, otherwise price from the nearest
        existing part for this customer and raise a question for the size.

        DRAWING DESCRIPTION (written by the reviewer):
        #{@quote.drawing_description}

      TXT
    end

    text = <<~TXT
      #{itar_block}#{customer_block}
      ENQUIRER: #{[@quote.enquirer_name, @quote.enquirer_email].compact_blank.join(' · ').presence || 'not given — take it from the enquiry'}

      MINIMUM PER PIECE: £#{'%.2f' % @quote.minimum_per_piece} — no part's each price (all treatments
      and masking summed) may be below this. Small parts cost nearly as much
      to jig, inspect and pack as large ones; the area formula alone under-
      prices them. If the sqft price comes out under the minimum, use the
      minimum and say so in the working. HAMS enforces it after you anyway.

      ENQUIRY:
      #{@quote.enquiry.presence || '(no text — work from the drawing)'}
    TXT

    text += "\n\nPREVIOUS PROPOSAL (prices shown at the rate card — HAMS applies any prime uplift after you):\n#{JSON.pretty_generate(base_proposal)}" if @quote.proposal.present?
    if @quote.reviewer_info.present?
      text += "\n\nADDITIONAL INFORMATION FROM THE REVIEWER (outranks the enquiry and your reading of the drawing):\n#{@quote.reviewer_info}"
    end

    blocks << { type: "text", text: text }
    blocks
  end

  def drawing_file_id(d)
    return d["anthropic_file_id"] if d["anthropic_file_id"].present?
    file_id = AnthropicFiles.upload_from_url(d["cloudinary_url"], filename: d["original_filename"],
                                             media_type: d["content_type"].presence || "image/jpeg") or return nil
    d["anthropic_file_id"] = file_id
    @quote.update_columns(drawings: @quote.drawings) # keep it for the next re-run
    file_id
  end
end
