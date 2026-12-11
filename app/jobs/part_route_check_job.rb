# app/jobs/part_route_check_job.rb
#
# "Route check" mode of the HAMS assistant, driven from the part page. A
# drawing has been uploaded to a part, or its specification pasted in, and
# the question is: is the route HAMS holds for this part the route the
# drawing calls for?
#
# Same shape as QuoteProposalJob: the database tool is read-only here and
# the output is ONE structured call, propose_route, which the part page
# renders as a set of differences for a person to accept or dismiss. The
# assistant proposes treatments, never operations - Part#apply_route_check!
# generates the route from the operation library when the proposal is
# accepted, so the assistant cannot put its own words on a route card.
class PartRouteCheckJob < AiAssistantJob
  queue_as :default

  MAX_FIX_ATTEMPTS = 3

  PROPOSE_TOOL = {
    name: "propose_route",
    description: "Submit your reading of the drawing/specification against the part. Call this exactly once, " \
                 "when the analysis is complete. Everything the part page shows comes from this call; text " \
                 "outside it is discarded. If HAMS answers with problems, fix them and call it again.",
    input_schema: {
      type: "object",
      required: %w[verdict summary reasoning],
      properties: {
        verdict: {
          type: "string", enum: %w[matches differs cannot_tell],
          description: "matches = the route HAMS holds is what the drawing/spec calls for (field corrections such as a blank thickness may still be proposed); " \
                       "differs = the process, thickness target, sealing, dye, masking, jig or aerospace flag should change; " \
                       "cannot_tell = the material given is not this part's drawing, is unreadable, or does not say enough"
        },
        summary:   { type: "string", description: "Two or three sentences a plater can read: what the drawing/spec calls for and whether the part agrees. No template names." },
        reasoning: { type: "string", description: "What you read and where (title block, note number, spec clause), and any doubt. Short." },
        specification:         { type: "string", description: "The part's specification text as it should read. Omit to leave it as it is." },
        material:              { type: "string", description: "Alloy designation as the shop says it ('6082', '7075-T6'). Omit to leave as is." },
        specified_thicknesses: { type: "string", description: "Coating thickness and tolerance the drawing/spec calls for ('25±5µm', '36–44µm'). Fill whenever the process has a thickness and the field is blank or wrong." },
        special_instructions:  { type: "string", description: "Only per the SPECIAL INSTRUCTIONS rule. Omit to leave as is." },
        aerospace_defense:     { type: "boolean", description: "True when the customer is aerospace/defence or the drawing shows the work is for a prime." },
        end_user_prime:        { type: "string", description: "The prime the drawing shows the work is for, if any." },
        template_part_id:      { type: "string", description: "For 'differs': the locked part whose treatments you copied." },
        treatments: {
          type: "array", items: { type: "object" },
          description: "REQUIRED for 'differs': the COMPLETE operation_selection.treatments for the part as it should be, in the stored shape copied from the template " \
                       "(type, operation_id, selected_jig_type, selected_alloy, target_thickness, sealing_method, dye_color, masking_methods...). Omit for 'matches' and 'cannot_tell'."
        },
        operation_selection_extra: { type: "object", description: "Other operation_selection keys the route needs (selected_enp_heat_treatment, selected_enp_pre_heat_treatment, enp_strip_type, selected_enp_alloy, selected_operations), copied from the template." },
        differences: {
          type: "array",
          description: "One entry per thing that should change, most important first. Empty for 'matches' with nothing to correct.",
          items: {
            type: "object", required: %w[what current proposed source],
            properties: {
              what:     { type: "string", description: "Process / Thickness / Sealing / Dye / Masking / Jig / Aerospace flag / Specification / Material" },
              current:  { type: "string", description: "What HAMS has now" },
              proposed: { type: "string", description: "What it should be" },
              source:   { type: "string", description: "Where the drawing/spec says so: 'note 4', 'title block finish box', 'DEF STAN 03-25 cl. 6'" }
            }
          }
        },
        questions: {
          type: "array",
          description: "Things the drawing does not settle and that change the route. Not price, not lead time.",
          items: { type: "object", required: %w[question],
                   properties: { question: { type: "string" }, suggested_answer: { type: "string" } } }
        }
      }
    }
  }.freeze

  def perform(part_id, run_id)
    @part   = Part.find(part_id)
    @run_id = run_id
    return unless current_run?

    @request_user = User.find_by(id: @part.route_check.dig("requested_by", "id"))
    @request_id   = nil
    @proposal     = nil
    @fix_attempts = 0
    @withhold     = @part.route_check["withhold_files"] == true

    content, sent = user_content
    run_proposal_loop([{ role: "user", content: content }])
    raise "The assistant finished without calling propose_route" unless @proposal

    @part.reload
    return unless current_run? # a newer request has replaced this one
    @part.write_route_check!(status: "proposed", proposed_at: Time.current.iso8601, error: nil,
                             proposal: @proposal, proposed_operations: @proposed_operations,
                             checked_against: checked_against(sent))
  rescue => e
    Rails.logger.error "[PartRouteCheckJob] #{part_id}: #{e.class}: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
    part = Part.find_by(id: part_id)
    part.write_route_check!(status: "failed", error: e.message.first(500)) if part && part.route_check["run_id"] == run_id
  end

  private

  def current_run?
    @part.route_check["run_id"] == @run_id && @part.route_check_status == "pending"
  end

  # A wrong route on the shop floor costs more than the thinking.
  def effort       = "high"
  def read_timeout = 600

  def tools
    [TOOLS.first, PROPOSE_TOOL]
  end

  def run_proposal_loop(messages)
    loop_messages = messages.dup
    iterations    = 0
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
        loop_messages << { role: "user", content: [{ type: "text", text: "You have not submitted your reading. Call propose_route now; put anything unresolved in questions." }] }
      when "max_tokens"
        raise "The reply was cut off at max_tokens (#{max_tokens})"
      when "refusal"
        raise "The model declined this request (#{response.dig('stop_details', 'category') || 'no category given'})"
      else
        raise "Unexpected stop_reason #{response['stop_reason']}"
      end
    end
  end

  def dispatch_tool(name, input)
    return super unless name == "propose_route"

    prop     = input.deep_stringify_keys
    problems = route_problems(prop)
    if problems.any?
      @fix_attempts += 1
      if @fix_attempts <= MAX_FIX_ATTEMPTS
        return { ok: false, problems: problems, note: "Nothing was recorded. Fix these and call propose_route again." }
      end
      # Out of attempts: record what it read, without a route to accept.
      prop["verdict"]   = "cannot_tell"
      prop["reasoning"] = "#{prop['reasoning']}\nHAMS could not build a route from the proposed treatments: #{problems.join('; ')}"
      prop.delete("treatments")
      @proposed_operations = nil
    end

    @proposal = prop
    { ok: true, note: "Recorded. Stop." }
  end

  # A 'differs' proposal must be something HAMS can actually build: the
  # route is generated here, from the library, exactly as it will be on
  # acceptance. Anything that would not build goes back to the model.
  def route_problems(prop)
    @proposed_operations = nil
    return [] unless prop["verdict"] == "differs"

    treatments = Array(prop["treatments"]).select { |t| t.is_a?(Hash) }
    return ["verdict is 'differs' but treatments is empty - give the complete treatments array for the part as it should be"] if treatments.empty?

    problems = []
    problems << "more than 5 treatments" if treatments.length > 5
    treatments.each_with_index do |t, i|
      problems << "treatment #{i + 1} (#{t['type']}) has no selected_jig_type" if t["selected_jig_type"].blank?
      problems << "treatment #{i + 1} has no type" if t["type"].blank?
    end
    return problems if problems.any?

    aero = prop.key?("aerospace_defense") ? prop["aerospace_defense"] : @part.aerospace_defense?
    ops  = Part.route_operations_for(treatments: treatments, aerospace_defense: aero,
                                     extra: prop["operation_selection_extra"] || {})
    main_ids = ops.map { |o| o.id.to_s }
    missing  = treatments.reject { |t| t["type"] == "stripping_only" }
                         .select { |t| t["operation_id"].blank? || !main_ids.include?(t["operation_id"].to_s) }
    if ops.empty?
      problems << "these treatments generate no operations - check each operation_id against the operation library"
    elsif missing.any?
      problems << "no library operation for operation_id #{missing.map { |t| t['operation_id'].inspect }.join(', ')} " \
                  "(aerospace_defense: #{aero ? true : false}) - use an id from Operation.all_operations(nil, #{aero ? true : false})"
    else
      prop["treatments"]   = treatments
      @proposed_operations = Part.compact_operations(ops)
    end
    problems
  rescue => e
    ["HAMS could not build a route from these treatments: #{e.class}: #{e.message}"]
  end

  # Read-only, like quote mode: a write is refused, not silently rolled back.
  # When the files are withheld the query tool must not be a way round it.
  def run_query(code)
    if WRITE_PATTERNS.any? { |p| code.match?(p) }
      return { blocked: true, reason: "Route check is read-only. The part is changed by the reviewer accepting your proposal, not by you." }
    end
    if @withhold && QuoteProposalJob::ITAR_PATTERNS.any? { |p| code.match?(p) }
      return { blocked: true, reason: "The files on this part are withheld (export-controlled). Work from the specification text." }
    end
    super
  end

  # ── Prompt ────────────────────────────────────────────────────────────

  def build_system_prompt
    [core_identity, business_context, customer_rules, pricing_rules, template_rules, route_check_rules, schema_section].compact.join("\n\n")
  end

  # The read half of CREATING PARTS: how to find a template. The write half
  # is deliberately absent.
  def template_rules
    part_creation.split("STEP 2 (write)").first
  end

  def route_check_rules
    <<~PROMPT
      ROUTE CHECK MODE — READ THIS CAREFULLY:
      A part already exists in HAMS. It may have been created with no drawing,
      its process assumed from the customer's nearest part. You have now been
      given its drawing and/or its specification text. Decide whether the part
      HAMS holds is the part the drawing calls for, and say exactly what should
      change. You change nothing yourself: your entire output is ONE call to
      propose_route, which a person reads and accepts or dismisses.

      IGNORE the pricing parts of the rate card. Price is not your business
      here. The rules that DO apply are the ones that decide configuration:
      SPECIFICATION → PROCESS, READING THICKNESS OFF A DRAWING (build-up is not
      film thickness), MASKING METHODS, JIG SELECTION, AEROSPACE / DEFENSE
      PRIMES and the customer rules.

      Work through it like this:
      1. Is this the right document? Check the part number (and issue) in the
         title block or text against the part. A drawing for a different part
         number is verdict "cannot_tell" — say what it is a drawing of. A
         supplier suffix ("-F1") or a later issue of the same number is the
         same part; a different issue is a difference to report, never
         something to change (you cannot change part_number or part_issue).
      2. Read what it calls for: process and spec (the spec number decides the
         process), coating thickness (film or build-up — say which), sealing,
         dye, alloy, what is masked and how, any feature that decides the jig,
         and whether the work is for a prime.
      3. Compare with PART AS HAMS HAS IT NOW in the message: the stored
         treatments, the route, the specification / material / thickness
         fields and the aerospace flag.
      4. If the treatments are right: verdict "matches". Still propose field
         corrections (a blank specified_thicknesses, a specification that
         should quote the drawing) — list each in differences.
      5. If anything about the treatments should change: verdict "differs".
         Find the template (STEP 1 above) whose treatments match what the
         drawing calls for, copy its treatments array, adjust it for this part
         (operation_id for the thickness and alloy, sealing_method, dye_color,
         masking_methods, selected_jig_type) and return the COMPLETE array in
         treatments. Check every operation_id exists:
           Operation.all_operations(nil, <aerospace true/false>).map(&:id)
         HAMS builds the route from your treatments using the operation
         library and tells you if it cannot; fix what it reports and call
         propose_route again.
      6. List every change in differences with WHERE the drawing says so. The
         reviewer accepts on the strength of that list: a difference with no
         source is a guess, and a guess belongs in questions instead.

      BE CONSERVATIVE. The reviewer will be told the route was checked against
      the drawing. If the drawing is silent on something (no thickness stated,
      sealing not mentioned), do not change it on a hunch — leave it as it is
      and raise a question. If the document is partly illegible, say which
      part. "cannot_tell" is a perfectly good answer.

      WHEN THE PART HAS BEEN RELEASED BEFORE (the message says so), HAMS will
      not rebuild its route from your proposal — a person decides what to do
      about a route that has already shipped. Report the differences exactly
      the same way; they matter more, not less.

      If only SPECIFICATION TEXT was given (no drawing), treat it as the
      customer's stated requirement and check the part against that alone.
    PROMPT
  end

  # → [content blocks, names of the files actually sent]
  def user_content
    blocks = []
    sent   = []

    unless @withhold
      @part.route_check_file_candidates.each do |f|
        type    = f["content_type"].to_s.downcase
        file_id = AnthropicFiles.upload_from_url(f["cloudinary_url"], filename: f["original_filename"], media_type: type)
        next if file_id.blank?
        blocks << AnthropicFiles.content_block(file_id, type, title: f["original_filename"])
        blocks << { type: "text", text: "(file on the part: #{f['original_filename']}, uploaded #{f['uploaded_at']})" }
        sent << f["original_filename"].to_s
      end
    end

    spec = @part.route_check["spec_text"]
    raise "Nothing to check against: no readable drawing on the part and no specification text" if sent.empty? && spec.blank?

    files_note =
      if @withhold
        "THE FILES ON THIS PART ARE WITHHELD FROM YOU (export-controlled). Do not ask for them or try to fetch them. " \
        "Work from the specification text below."
      elsif sent.empty?
        "No drawing was supplied."
      else
        "#{sent.length} file(s) from the part are above. The most recently uploaded is last and is the one this check was asked for; " \
        "earlier files may be photos or older drawings."
      end

    blocks << { type: "text", text: <<~TXT }
      ROUTE CHECK for #{@part.part_number} / #{@part.part_issue} — #{@part.customer&.name}
      #{files_note}

      #{@part.route_check_brief}
      SPECIFICATION TEXT PASTED BY THE REVIEWER:
      #{spec.presence || '(none)'}
    TXT
    [blocks, sent]
  end

  def checked_against(sent)
    parts = []
    parts << sent.join(", ") if sent.any?
    parts << "pasted specification text" if @part.route_check["spec_text"].present?
    parts.join(" + ")
  end
end
