class PartsController < ApplicationController
 before_action :set_part, only: [:show, :edit, :update, :destroy, :toggle_enabled, :toggle_aerospace_defense,
                                  :insert_operation, :reorder_operation, :delete_operation,
                                  :update_locked_operation, :search_operations,
                                  :search_alternates, :add_alternate, :remove_alternate, :update_alternate,
                                  :upload_file, :delete_file, :download_file,
                                  :request_route_check, :accept_route_check, :dismiss_route_check]

  def index
    @parts = Part.includes(:customer)
                .order(:part_number, :part_issue)

    # Search by part number, issue, customer name, specification, description or material
    if params[:search].present?
      term = "%#{params[:search].strip}%"
      @parts = @parts.joins(:customer).where(
        "parts.part_number ILIKE :q OR " \
        "parts.part_issue ILIKE :q OR " \
        "organizations.name ILIKE :q OR " \
        "parts.specification ILIKE :q OR " \
        "parts.description ILIKE :q OR " \
        "parts.material ILIKE :q",
        q: term
      )
    end

    # Add pagination (using kaminari gem)
    @parts = @parts.page(params[:page]).per(25) # 25 parts per page

    # Works-order counts for just this page's parts — two flat queries, no N+1,
    # no loading WO rows into memory. active == voided: false.
    part_ids          = @parts.map(&:id)
    @total_wo_counts  = WorksOrder.where(part_id: part_ids).group(:part_id).count
    @active_wo_counts = WorksOrder.active.where(part_id: part_ids).group(:part_id).count

    # Deletability, resolved in one extra query instead of two per row.
    # Part#can_be_deleted? is (no works orders) AND (nothing replaces it).
    # @total_wo_counts.keys already gives the parts that have works orders, so
    # we only need the set of parts that are pointed at by some replaces_id.
    replaced_ids        = Part.where(replaces_id: part_ids).distinct.pluck(:replaces_id)
    @deletable_part_ids = (part_ids - @total_wo_counts.keys - replaced_ids).to_set
  end

  def show
    @works_orders = @part.works_orders
                        .includes(:customer_order)
                        .order(created_at: :desc)
                        .limit(10)
  end

  def new
    @part = Part.new
    @customers = Organization.enabled.order(:name)

    # Pre-select customer if coming from works order form
    if params[:customer_id].present?
      @part.customer_id = params[:customer_id]
    end

    # Set up for complex form (formerly PPI form)
    @part.customisation_data = { "operation_selection" => {} }
  end

 def create
  @part = Part.new(part_params)

  # Set defaults for new parts with processing instructions
  @part.process_type = determine_process_type if @part.process_type.blank?

  # NEW: Check if this is a copy operation - skip treatment validation
  is_copy_operation = params[:switch_to_manual] == 'true' && params[:locked_operations].present?

  # Check validation BEFORE manual mode switch (but skip treatment validation for copies)
  if params[:switch_to_manual] == 'true'
    unless is_copy_operation || @part.valid?
      load_form_data_for_errors
      render :new, status: :unprocessable_entity
      return
    end

    # Handle manual mode switch - generate operations and lock them before save
    begin
      # Check if we have locked_operations from the copy functionality
      if params[:locked_operations].present?
        # Convert ActionController::Parameters to hash and then map
        locked_operations_hash = params[:locked_operations].to_unsafe_h
        display_names_hash = params[:locked_operations_display_names]&.to_unsafe_h || {}

        # Rebuild the copied operations SERVER-SIDE from the source part. The
        # form only round-trips operation_text + display_name (which the user
        # may have edited in the modal); everything else - real library id,
        # process_type, OCV spec, vat numbers - is taken from the source part's
        # operations. Previously this branch invented "COPIED_OP_n" / "manual" /
        # no ocv, which broke the paperless gate and dropped OCV capture on
        # every copied ENP part.
        source_part = params[:source_part_id].present? ? Part.find_by(id: params[:source_part_id]) : nil

        # A copy with no source part has nothing to rebuild from: every op
        # would fall back to "COPIED_OP_n" / "manual" with no OCV spec, and
        # the part would get no treatments and no aerospace flag - so its
        # contract review is not recognised and it reads as standard work
        # whatever it was copied from. Four parts were made that way in Nov-
        # Dec 2026 (the form occasionally loses source_part_id). Refuse,
        # loudly, rather than save one.
        if source_part.nil?
          Rails.logger.warn "=== PART COPY without a source part (source_part_id=#{params[:source_part_id].inspect}, " \
                            "user #{Current.user&.email_address}) - refused ==="
          @part.errors.add(:base, "The copy lost track of the part it was copied from, so nothing was saved. " \
                                  "Open the copy dialog, pick the source part again and save.")
          load_form_data_for_errors
          render :new, status: :unprocessable_entity
          return
        end

        source_ops  = source_part.get_operations_with_auto_ops

        # Text lookup for source ops whose (normalised) text is unique, so an
        # op still matches even if the modal ever posts positions that don't
        # line up with source order. Ambiguous texts fall back to position.
        normalise = ->(t) { t.to_s.downcase.gsub(/\s+/, " ").strip }
        by_text = source_ops.group_by { |op| normalise.call(op.operation_text) }

        locked_ops = locked_operations_hash.map do |position, operation_text|
          pos = position.to_i
          text_matches = by_text[normalise.call(operation_text)] || []
          src = (text_matches.length == 1 ? text_matches.first : nil) || source_ops[pos - 1]

          display_name = display_names_hash[position].presence ||
                         (src.respond_to?(:display_name) ? src.display_name : nil) ||
                         "Operation #{position}"
          {
            "id" => (src&.id.presence || "COPIED_OP_#{pos}"),
            "display_name" => display_name,
            "operation_text" => operation_text.to_s,
            "position" => pos,
            "specifications" => (src.respond_to?(:specifications) ? (src.specifications || "") : ""),
            "vat_numbers" => (src.respond_to?(:vat_numbers) ? (src.vat_numbers || []) : []),
            "process_type" => ((src.respond_to?(:process_type) && src.process_type.presence) || "manual"),
            "target_thickness" => (src.respond_to?(:target_thickness) ? (src.target_thickness || 0) : 0),
            "auto_inserted" => (src.respond_to?(:auto_inserted?) ? src.auto_inserted? : false),
            "ocv" => (src.respond_to?(:ocv) ? src.ocv&.deep_stringify_keys : nil),
            "alternates" => (src.respond_to?(:alternates) ? src.alternates : nil).presence
          }.compact
        end.sort_by { |op| op["position"] }

      else
        # Generate operations from current configuration (original behavior)
        current_ops = @part.get_operations_with_auto_ops

        if current_ops.empty?
          @part.errors.add(:base, "No operations found to switch to manual mode. Please configure treatments first.")
          load_form_data_for_errors
          render :new, status: :unprocessable_entity
          return
        end

        locked_ops = current_ops.map.with_index do |op, index|
          {
            "id" => op.id,
            "display_name" => op.display_name,
            "operation_text" => op.operation_text,
            "position" => index + 1,
            "specifications" => op.respond_to?(:specifications) ? (op.specifications || '') : '',
            "vat_numbers" => op.respond_to?(:vat_numbers) ? (op.vat_numbers || []) : [],
            "process_type" => op.respond_to?(:process_type) ? op.process_type : 'manual',
            "target_thickness" => op.respond_to?(:target_thickness) ? (op.target_thickness || 0) : 0,
            "auto_inserted" => op.respond_to?(:auto_inserted?) ? op.auto_inserted? : false,
            "ocv" => op.respond_to?(:ocv) ? op.ocv&.deep_stringify_keys : nil,
            "alternates" => (op.respond_to?(:alternates) ? op.alternates : nil).presence
          }.compact
        end
      end

      # Lock the operations before saving
      @part.customisation_data = @part.customisation_data.dup || {}
      @part.customisation_data["operation_selection"] ||= {}
      @part.customisation_data["operation_selection"]["locked"] = true
      @part.customisation_data["operation_selection"]["locked_operations"] = locked_ops

      # Copy treatment metadata from the source part (aerospace flag, treatment types,
      # ENP settings etc.) so the new part knows what processes it uses.
      # This drives film reading requirements during booking out.
      if params[:source_part_id].present?
        source_part = Part.find_by(id: params[:source_part_id])
        if source_part
          @part.copied_from = source_part
          source_op_sel = source_part.customisation_data.dig("operation_selection") || {}
          @part.customisation_data["operation_selection"]["treatments"] = source_op_sel["treatments"] if source_op_sel["treatments"].present?
          @part.customisation_data["operation_selection"]["aerospace_defense"] = source_part.aerospace_defense?
          @part.customisation_data["operation_selection"]["selected_enp_pre_heat_treatment"] = source_part.selected_enp_pre_heat_treatment if source_part.enp_pre_heat_treatment_selected?
          @part.customisation_data["operation_selection"]["selected_enp_heat_treatment"] = source_part.selected_enp_heat_treatment if source_part.enp_heat_treatment_selected?
          @part.customisation_data["operation_selection"]["enp_strip_type"] = source_op_sel["enp_strip_type"] if source_op_sel["enp_strip_type"].present?
          @part.process_type = source_part.process_type if source_part.process_type.present?
        end
      end

    rescue => e
      @part.errors.add(:base, "Failed to switch to manual mode: #{e.message}")
      load_form_data_for_errors
      render :new, status: :unprocessable_entity
      return
    end
  end

  # MODIFIED: Skip treatment validation for copy operations
  if is_copy_operation
    @part.define_singleton_method(:skip_treatment_validation?) { true }
  end

  if @part.save
    if params[:switch_to_manual] == 'true'
      redirect_to edit_part_path(@part), notice: 'Part created and switched to manual editing mode. You can now customize each operation.'
    else
      redirect_to @part, notice: 'Part was successfully created.'
    end
  else
    load_form_data_for_errors
    render :new, status: :unprocessable_entity
  end
end

  def edit
    @customers = [@part.customer] # Don't allow changing customer on existing part

    # Auto-lock existing parts that don't have the locked operations structure
    if @part.persisted? && !@part.has_locked_operations_data?
      @part.auto_lock_for_editing!
    end

    # Ensure customisation_data structure exists for unlocked parts (shouldn't happen for persisted parts)
    if !@part.locked_for_editing?
      @part.customisation_data = { "operation_selection" => {} } if @part.customisation_data.blank?
    end
  end

  def update
    # Handle manual mode switch for existing parts
    if params[:switch_to_manual] == 'true'
      begin
        # Generate operations from current configuration
        current_ops = @part.get_operations_with_auto_ops

        if current_ops.empty?
          redirect_to edit_part_path(@part), alert: 'No operations found to switch to manual mode. Please configure treatments first.'
          return
        end

        # Update with new data first, then lock operations
        if @part.update(part_params)
          # Auto-lock will happen due to the callback
          redirect_to edit_part_path(@part), notice: 'Part updated and switched to manual editing mode.'
          return
        else
          @customers = [@part.customer]
          render :edit, status: :unprocessable_entity
          return
        end

      rescue => e
        redirect_to edit_part_path(@part), alert: "Failed to switch to manual mode: #{e.message}"
        return
      end
    end

    # Handle locked operations updates (text changes only)
    if @part.locked_for_editing? && params[:locked_operations].present?
      # FIRST update the part details
      if @part.update(part_params)
        # THEN update the locked operations text
        if update_locked_operations_text
          redirect_to @part, notice: 'Part and operations were successfully updated.'
        else
          @customers = [@part.customer]
          render :edit, status: :unprocessable_entity
        end
      else
        @customers = [@part.customer]
        render :edit, status: :unprocessable_entity
      end
      return
    end

    # Standard update - just update the part directly
    if @part.update(part_params)
      redirect_to @part, notice: 'Part was successfully updated.'
    else
      @customers = [@part.customer]
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    if @part.can_be_deleted?
      @part.destroy
      redirect_to parts_url, notice: 'Part was successfully deleted.'
    else
      redirect_to @part, alert: 'Cannot delete part with associated works orders.'
    end
  end

  def toggle_enabled
    @part.update!(enabled: !@part.enabled)
    status = @part.enabled? ? 'enabled' : 'disabled'
    redirect_to @part, notice: "Part was successfully #{status}."
  end

  def search
    # AJAX endpoint for autocomplete/search functionality
    if params[:q].present?
      search_term = params[:q].upcase.strip
      @parts = Part.enabled
                  .includes(:customer)
                  .where(
                    "UPPER(part_number) ILIKE ? OR UPPER(part_issue) ILIKE ?",
                    "%#{search_term}%", "%#{search_term}%"
                  )
                  .limit(20)

      # Filter by customer if provided
      if params[:customer_id].present?
        @parts = @parts.for_customer(params[:customer_id])
      end
    else
      @parts = Part.none
    end

    respond_to do |format|
      format.json do
        render json: @parts.map { |part|
          {
            id: part.id,
            part_number: part.part_number,
            customer_name: part.customer.name,
            customer_id: part.customer_id,
            specification: part.specification,
            operations_summary: part.operations_summary
          }
        }
      end
      format.html { render :index }
    end
  end

  # Operations endpoints for the complex treatment form (formerly PPI endpoints)
  def filter_operations
    criteria = filter_params

    # Extract thickness for ENP operations
    target_thickness = criteria[:target_thicknesses]&.first

    # Start with all operations - pass thickness to ENP operations
    operations = Operation.all_operations(target_thickness)

    # Filter by anodising types - include stripping_only and exclude auto-inserted operations
    if criteria[:anodising_types].present?
      # Handle stripping_only as a special case
      if criteria[:anodising_types].include?('stripping_only')
        # For strip-only treatments, get stripping operations
        stripping_operations = Operation.stripping_operations
        operations = operations.select { |op|
          criteria[:anodising_types].include?(op.process_type) || op.process_type == 'stripping'
        } + stripping_operations
      else
        operations = operations.select { |op| criteria[:anodising_types].include?(op.process_type) }
      end
    end

    # Exclude auto-inserted operations from manual selection
    operations = operations.reject { |op| op.auto_inserted? }

    # Filter by alloys (skip for stripping_only)
    if criteria[:alloys].present?
      operations = operations.select { |op|
        op.process_type == 'stripping' || (op.alloys & criteria[:alloys]).any?
      }
    end

    # Filter by anodic classes (skip for chromic anodising and stripping)
    if criteria[:anodic_classes].present?
      operations = operations.select { |op|
        if op.process_type == 'chromic_anodising' || op.process_type == 'stripping'
          true
        else
          (op.anodic_classes & criteria[:anodic_classes]).any?
        end
      }
    end

    # Filter by ENP types
    if criteria[:enp_types].present?
      operations = operations.select { |op| op.enp_type.present? && criteria[:enp_types].include?(op.enp_type) }
    end

    # Filter by target thickness (with tolerance) - skip for chromic anodising, stripping, and other non-thickness operations
    if criteria[:target_thicknesses].present?
      operations = operations.select do |op|
        if op.process_type.in?(['chemical_conversion', 'electroless_nickel_plating', 'chromic_anodising', 'enp_heat_treatment', 'enp_post_heat_treatment', 'enp_baking', 'local_treatment', 'stripping'])
          true
        else
          criteria[:target_thicknesses].any? do |target|
            (op.target_thickness - target).abs <= 2.5
          end
        end
      end

      # Sort by closest thickness match
      if criteria[:target_thicknesses].length == 1
        target = criteria[:target_thicknesses].first
        operations = operations.sort_by do |op|
          if op.process_type.in?(['chemical_conversion', 'electroless_nickel_plating', 'chromic_anodising', 'enp_heat_treatment', 'enp_post_heat_treatment', 'enp_baking', 'local_treatment', 'stripping'])
            0
          else
            (op.target_thickness - target).abs
          end
        end
      end
    end

    # Convert to JSON format
    results = operations.map do |op|
      {
        id: op.id,
        display_name: op.display_name,
        operation_text: op.operation_text,
        vat_options_text: op.vat_options_text,
        target_thickness: op.target_thickness,
        process_type: op.process_type,
        alloys: op.alloys,
        anodic_classes: op.anodic_classes,
        specifications: op.specifications,
        enp_type: op.enp_type,
        deposition_rate_range: op.deposition_rate_range,
        time: op.time
      }
    end

    render json: results
  end

  def operation_details
    operation_ids = params[:operation_ids] || []
    target_thickness = params[:target_thickness]&.to_f

    all_operations = Operation.all_operations(target_thickness)

    results = operation_ids.map do |op_id|
      operation = all_operations.find { |op| op.id == op_id }
      if operation
        {
          id: operation.id,
          display_name: operation.display_name,
          operation_text: operation.operation_text,
          vat_options_text: operation.vat_options_text,
          target_thickness: operation.target_thickness,
          process_type: operation.process_type,
          specifications: operation.specifications,
          enp_type: operation.enp_type,
          deposition_rate_range: operation.deposition_rate_range,
          time: operation.time
        }
      end
    end.compact

    render json: results
  end

  def preview_operations
    treatments_data = parse_treatments_param(params[:treatments_data])
    selected_alloy = params[:selected_alloy]
    selected_operations = parse_json_param(params[:selected_operations]) || []
    enp_strip_type = params[:enp_strip_type] || 'nitric'
    aerospace_defense = params[:aerospace_defense] || false
    selected_enp_pre_heat_treatment = params[:selected_enp_pre_heat_treatment]
    selected_enp_heat_treatment = params[:selected_enp_heat_treatment]

    # Get operations using the updated treatment cycle system - includes correct stripping sequence:
    # For anodising cycles: Degrease → Strip → DeOx → Main Operation
    # For strip-only: Degrease → Strip → DeOx
    # Also includes OCV, foil verification, water break, and ENP heat treatments

      Rails.logger.info "🔍 preview_operations aerospace_defense param: #{params[:aerospace_defense].inspect}"

    operations_with_auto_ops = Part.simulate_operations_with_auto_ops(
      treatments_data,
      nil,  # selected_jig_type no longer used globally
      selected_alloy,
      selected_operations,
      enp_strip_type,
      aerospace_defense, # This parameter enables water break, foil verification, and OCV insertion
      selected_enp_heat_treatment,
      selected_enp_pre_heat_treatment
    )

    render json: { operations: operations_with_auto_ops }
  end

  def insert_operation
    position = params[:position]&.to_i
    operation_id = params[:operation_id].presence
    operation_text = params[:operation_text]
    display_name = params[:display_name]

    if position.nil? || (operation_id.blank? && operation_text.blank?)
      render json: { success: false, error: 'Position and operation text are required' }, status: :unprocessable_entity
      return
    end

    inserted =
      if operation_id
        # Known library operation: keep its real identity/metadata, allowing the
        # user's (possibly edited) name and text to override.
        @part.insert_library_operation_at(position, operation_id, display_name, operation_text)
      else
        @part.insert_operation_at(position, operation_text, display_name)
      end

    if inserted
      @part.reload
      render json: {
        success: true,
        message: 'Operation inserted successfully',
        operations: serialize_locked_operations(@part)
      }
    else
      # A refused save (e.g. the 2014 vat rule) leaves its reason on the part.
      render json: { success: false, error: @part.errors.full_messages.to_sentence.presence || 'Failed to insert operation' }, status: :unprocessable_entity
    end
  rescue => e
    render json: { success: false, error: 'An error occurred while inserting the operation' }, status: :internal_server_error
  end

  # Free-text search of the operations library, used by the "add operation"
  # modal so users preferentially pick a known operation over a rogue custom one.
  def search_operations
    query = params[:q].to_s.strip
    if query.length < 2
      render json: []
      return
    end

    matches = @part.searchable_library_operations
                   .select { |op| operation_matches?(op, query) }
                   .first(15)

    render json: matches.map { |op| operation_json(op) }
  end

  def reorder_operation
    @part = Part.find(params[:id])

    from_position = params[:from_position]&.to_i
    to_position = params[:to_position]&.to_i

    if from_position.nil? || to_position.nil?
      render json: { success: false, error: 'Both from_position and to_position are required' }, status: :unprocessable_entity
      return
    end

    if @part.reorder_operation(from_position, to_position)
      render json: {
        success: true,
        message: 'Operation reordered successfully',
        operations: serialize_locked_operations(@part)
      }
    else
      render json: {
        success: false,
        error: 'Failed to reorder operation'
      }, status: :unprocessable_entity
    end
  rescue => e
    render json: {
      success: false,
      error: 'An error occurred while reordering the operation'
    }, status: :internal_server_error
  end

  def delete_operation
    @part = Part.find(params[:id])

    position = params[:position]&.to_i

    if position.nil?
      render json: { success: false, error: 'Position is required' }, status: :unprocessable_entity
      return
    end

    if @part.delete_operation_at(position)
      render json: {
        success: true,
        message: 'Operation deleted successfully',
        operations: serialize_locked_operations(@part)
      }
    else
      render json: {
        success: false,
        error: 'Failed to delete operation'
      }, status: :unprocessable_entity
    end
  rescue => e
    render json: {
      success: false,
      error: 'An error occurred while deleting the operation'
    }, status: :internal_server_error
  end

  def update_locked_operation
    position = params[:position]&.to_i
    operation_text = params[:operation_text]

    if position.nil?
      render json: { success: false, error: 'Position is required' }
      return
    end

    if @part.update_locked_operation!(position, operation_text)
      render json: { success: true }
    else
      render json: { success: false, error: 'Failed to update operation' }
    end
  rescue ActiveRecord::RecordInvalid => e
    render json: { success: false, error: e.record.errors.full_messages.to_sentence }
  rescue => e
    render json: { success: false, error: 'An error occurred while updating the operation' }
  end

  # --- Alternate operations -------------------------------------------------
  # An alternate is a library op that may be run INSTEAD of the locked op at
  # a position (e.g. the same hard anodise in vat 2 rather than vat 5). The
  # search is scoped to the primary's process family so nothing else can be
  # attached; see Part#alternate_candidates_for.

  def search_alternates
    position = params[:position]&.to_i
    query = params[:q].to_s.strip
    if position.nil? || position < 1
      render json: []
      return
    end

    candidates = @part.alternate_candidates_for(position)
    candidates = candidates.select { |op| operation_matches?(op, query) } if query.length >= 2
    render json: candidates.first(15).map { |op| operation_json(op).merge(vat_numbers: (op.respond_to?(:vat_numbers) ? op.vat_numbers : [])) }
  end

  def add_alternate
    position = params[:position]&.to_i
    operation_id = params[:operation_id].presence

    if position.nil? || operation_id.blank?
      render json: { success: false, error: 'Position and library operation are required' }, status: :unprocessable_entity
      return
    end

    if @part.add_alternate_operation!(position, operation_id)
      @part.reload
      render json: { success: true, message: 'Alternate added', operations: serialize_locked_operations(@part) }
    else
      render json: { success: false, error: 'Could not add that alternate - it must be a library operation of the same process type, not already on this operation' }, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordInvalid => e
    render json: { success: false, error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
  rescue => e
    render json: { success: false, error: 'An error occurred while adding the alternate' }, status: :internal_server_error
  end

  def remove_alternate
    position = params[:position]&.to_i
    index = params[:index]&.to_i

    if position.nil? || index.nil?
      render json: { success: false, error: 'Position and index are required' }, status: :unprocessable_entity
      return
    end

    if @part.remove_alternate_operation!(position, index)
      @part.reload
      render json: { success: true, message: 'Alternate removed', operations: serialize_locked_operations(@part) }
    else
      render json: { success: false, error: 'Failed to remove alternate' }, status: :unprocessable_entity
    end
  rescue => e
    render json: { success: false, error: 'An error occurred while removing the alternate' }, status: :internal_server_error
  end

  def update_alternate
    position = params[:position]&.to_i
    index = params[:index]&.to_i

    if position.nil? || index.nil?
      render json: { success: false, error: 'Position and index are required' }
      return
    end

    if @part.update_alternate_operation!(position, index, params[:operation_text])
      render json: { success: true }
    else
      render json: { success: false, error: 'Failed to update alternate' }
    end
  rescue => e
    render json: { success: false, error: 'An error occurred while updating the alternate' }
  end

  # Search all parts across all customers (for copy functionality)
  def search_all_parts
    if params[:q].present?
      search_term = params[:q].upcase.strip
      @parts = Part.enabled
                  .includes(:customer)
                  .where(
                    "UPPER(part_number) ILIKE ? OR UPPER(description) ILIKE ?",
                    "%#{search_term}%", "%#{search_term}%"
                  )
                  .order(:part_number, :part_issue)
                  .limit(50) # Limit to prevent large result sets
    else
      @parts = Part.none
    end

    respond_to do |format|
      format.json do
        render json: @parts.map { |part|
          {
            id: part.id,
            part_number: part.part_number,
            customer_name: part.customer.name,
            customer_id: part.customer_id,
            specification: part.specification,
            operations_summary: part.operations_summary,
            description: part.description
          }
        }
      end
    end
  end

  # Get operations from a part for copying
  def copy_operations
    @part = Part.find(params[:id])

    begin
      # Get operations from the source part
      operations = @part.get_operations_with_auto_ops

      if operations.empty?
        render json: {
          success: false,
          error: 'No operations found for this part'
        }
        return
      end

      # Format operations for the frontend - INCLUDING proper display names
      formatted_operations = operations.map.with_index do |operation, index|
        {
          id: operation.id,
          display_name: operation.display_name,  # This is the proper name like "Contract Review", "Standard Anodising", etc.
          operation_text: operation.operation_text,
          position: index + 1,
          specifications: operation.respond_to?(:specifications) ? (operation.specifications || '') : '',
          vat_numbers: operation.respond_to?(:vat_numbers) ? (operation.vat_numbers || []) : [],
          process_type: operation.respond_to?(:process_type) ? (operation.process_type || 'manual') : 'manual',
          target_thickness: operation.respond_to?(:target_thickness) ? (operation.target_thickness || 0) : 0,
          auto_inserted: operation.respond_to?(:auto_inserted?) ? operation.auto_inserted? : false
        }
      end

      render json: {
        success: true,
        operations: formatted_operations,
        source_part: @part.part_number,
        customer_name: @part.customer.name
      }
    rescue => e
      render json: {
        success: false,
        error: 'An error occurred while copying operations'
      }, status: :internal_server_error
    end
  end

  def toggle_aerospace_defense
    current_status = @part.aerospace_defense?

    # Update the customisation_data
    @part.customisation_data = @part.customisation_data.dup || {}
    @part.customisation_data["operation_selection"] ||= {}
    @part.customisation_data["operation_selection"]["aerospace_defense"] = !current_status

    if @part.save
      # The locked ops' OCV specs were resolved for the OLD flag; redo them
      # for the new one or the process record keeps the old capture shape.
      @part.reresolve_locked_ocv_specs!
      status = @part.aerospace_defense? ? 'Aerospace/Defense' : 'Standard'
      redirect_to @part, notice: "Part successfully reclassified as #{status}."
    else
      redirect_to @part, alert: 'Failed to update aerospace/defense classification.'
    end
  end

  # UPDATED upload_file method
  def upload_file
    if params[:file].present?
      if @part.upload_file(params[:file])
        redirect_to @part, notice: 'File uploaded successfully.'
      else
        redirect_to @part, alert: "Failed to upload: #{@part.errors.full_messages.join(', ')}"
      end
    else
      redirect_to @part, alert: 'Please select a file.'
    end
  end

  # UPDATED delete_file method
  def delete_file
    index = params[:index].to_i
    if @part.delete_file(index)
      redirect_to @part, notice: 'File deleted successfully.'
    else
      redirect_to @part, alert: "Failed to delete: #{@part.errors.full_messages.join(', ')}"
    end
  end

  # NEW download_file method (following NCR pattern)
  def download_file
    index = params[:index].to_i

    if index < 0 || index >= @part.files.length
      redirect_to @part, alert: 'File not found.'
      return
    end

    begin
      Rails.logger.info "Starting download for Part #{@part.display_name} file #{index}"

      # Generate a signed URL with attachment flag for download (same as NCR)
      download_url = @part.generate_file_download_url(index)

      if download_url
        Rails.logger.info "Generated download URL, redirecting to Cloudinary"
        redirect_to download_url, allow_other_host: true
      else
        Rails.logger.error "Failed to generate download URL"
        redirect_to @part, alert: 'Unable to generate download link. Please try again.'
      end

    rescue => e
      Rails.logger.error "Download error: #{e.class} - #{e.message}"
      redirect_to @part, alert: "Download failed: #{e.message}"
    end
  end

  # --- Route check ----------------------------------------------------------
  # Check the part's route against its drawing and/or pasted specification
  # text. PartRouteCheckJob proposes; nothing on the part changes until the
  # proposal is accepted here. See PartRouteCheck (model concern).
  #
  # Routes (inside `resources :parts do ... member do`):
  #   post  :request_route_check
  #   patch :accept_route_check
  #   patch :dismiss_route_check

  def request_route_check
    spec     = params[:spec_text].to_s.strip
    withhold = params[:withhold_files] == "1"

    if params[:file].present? && !@part.upload_file(params[:file])
      redirect_to part_path(@part, anchor: "route-check"), alert: "Failed to upload: #{@part.errors.full_messages.join(', ')}"
      return
    end

    readable = withhold ? [] : @part.route_check_file_candidates
    if spec.blank? && readable.empty?
      redirect_to part_path(@part, anchor: "route-check"),
                  alert: (withhold ? "With the files withheld, paste the specification text to check against." :
                                     "Attach a drawing (PDF or image) or paste the specification text. DWG/DXF files can't be read.")
      return
    end

    run_id = @part.start_route_check!(user: Current.user, spec_text: spec, withhold_files: withhold)
    PartRouteCheckJob.perform_later(@part.id, run_id)
    redirect_to part_path(@part, anchor: "route-check"),
                notice: "Checking the route against #{readable.any? ? 'the drawing' : 'the specification text'} — usually a minute or two. Nothing changes until you accept the result."
  end

  def accept_route_check
    result = @part.apply_route_check!(user: Current.user, discard_works_order_ids: params[:discard_works_order_ids])

    notice = result[:regenerated] ? "Route regenerated from the proposal." : "Part marked as checked — the route was already right."
    notice += " Process record discarded on #{result[:discarded].to_sentence} (back in contract review)." if result[:discarded].any?
    notice += " Left its process group: #{result[:ungrouped].to_sentence}." if result[:ungrouped].any?
    if result[:kept_old_route].any?
      redirect_to part_path(@part, anchor: "route-check"),
                  alert: "#{notice} STILL ON THE OLD ROUTE: #{result[:kept_old_route].to_sentence} — the frozen process record was kept. Discard it on the works order to pick up the new route."
    else
      redirect_to part_path(@part, anchor: "route-check"), notice: notice
    end
  rescue => e
    redirect_to part_path(@part, anchor: "route-check"), alert: "Nothing was changed: #{e.message}"
  end

  def dismiss_route_check
    @part.dismiss_route_check!(Current.user)
    redirect_to part_path(@part, anchor: "route-check"), notice: "Proposal dismissed. The part is unchanged."
  end

  private

  def operation_params
    params.permit(:position, :operation_text, :display_name, :operation_id, :from_position, :to_position)
  end

  # Shared JSON shape for a part's locked operations (used by insert/reorder/delete).
  def serialize_locked_operations(part)
    part.locked_operations.map do |op|
      {
        id: op["id"],
        display_name: op["display_name"],
        operation_text: op["operation_text"],
        position: op["position"],
        specifications: op["specifications"],
        vat_numbers: op["vat_numbers"] || [],
        process_type: op["process_type"],
        target_thickness: op["target_thickness"] || 0,
        auto_inserted: op["auto_inserted"] || false,
        alternates: Array(op["alternates"]).map { |a| a.slice("id", "display_name", "operation_text", "vat_numbers", "target_thickness") }
      }
    end
  end

  # JSON shape for a single library Operation suggestion.
  def operation_json(op)
    {
      id: op.id,
      display_name: operation_display_name(op),
      operation_text: op.operation_text,
      specifications: op.respond_to?(:specifications) ? op.specifications : nil,
      process_type: op.respond_to?(:process_type) ? op.process_type : nil,
      target_thickness: op.respond_to?(:target_thickness) ? op.target_thickness : nil
    }
  end

  # Some library operations (e.g. degrease) carry no explicit display name;
  # fall back to a humanised id so suggestions are never blank.
  def operation_display_name(op)
    name = op.display_name if op.respond_to?(:display_name)
    name.presence || op.id.to_s.titleize
  end

  # Match an operation against a free-text query. Separators are normalised so
  # "C8", "C-8" and "c 8" are equivalent, and every query token must appear
  # somewhere across the id, display name and operation text.
  def operation_matches?(op, query)
    haystack = [op.id, operation_display_name(op), op.operation_text].compact.join(" ").downcase
    spaced = haystack.gsub(/[^a-z0-9]+/, " ").squish
    squished = haystack.gsub(/[^a-z0-9]+/, "")

    q = query.downcase
    q_squished = q.gsub(/[^a-z0-9]+/, "")
    tokens = q.gsub(/[^a-z0-9]+/, " ").split
    return false if tokens.empty?

    tokens.all? { |t| spaced.include?(t) } ||
      (q_squished.length >= 2 && squished.include?(q_squished))
  end

  def set_part
    @part = Part.find(params[:id])
  end

  def part_params
    params.require(:part).permit(
      :customer_id, :part_number, :part_issue, :enabled,
      :special_instructions, :material, :specified_thicknesses,
      :process_type, :description, :each_price, :specification,
      customisation_data: {}
    )
  end

  def filter_params
    params.permit(
      anodising_types: [],
      alloys: [],
      target_thicknesses: [],
      anodic_classes: [],
      enp_types: []
    )
  end

  def load_form_data_for_errors
    @customers = Organization.enabled.order(:name)
  end

  def determine_process_type
    treatments_json = part_params.dig(:customisation_data, "operation_selection", "treatments")
    return 'anodising' if treatments_json.blank?

    treatments = parse_json_param(treatments_json)
    return 'anodising' if treatments.empty?

    first_treatment = treatments.first
    treatment_type = first_treatment&.dig("type")

    # Map treatment types to process types
    case treatment_type
    when 'stripping_only'
      'stripping'
    when 'electroless_nickel_plating'
      'electroless_nickel_plating'
    when 'chemical_conversion'
      'chemical_conversion'
    else
      'anodising'
    end
  end

  def update_locked_operations_text
    return false unless @part.locked_for_editing?

    locked_operations_params = params[:locked_operations] || {}
    success = true

    locked_operations_params.each do |position, operation_text|
      result = @part.update_locked_operation!(position.to_i, operation_text)
      unless result
        success = false
      end
    end

    # Alternate route text edits ride the same form: alternate_operations[pos][idx]
    (params[:alternate_operations] || {}).each do |position, by_index|
      by_index.to_unsafe_h.each do |index, text|
        success = false unless @part.update_alternate_operation!(position.to_i, index.to_i, text)
      end
    end

    success
  rescue ActiveRecord::RecordInvalid
    # A refused edit (e.g. the 2014 vat rule): the reasons are on @part.errors
    # and the edit page re-renders with them.
    false
  end

  # Helper method to parse JSON parameters safely
  def parse_json_param(param)
    return [] if param.blank?
    return param if param.is_a?(Array) # Already parsed

    JSON.parse(param)
  rescue JSON::ParserError => e
    []
  end

  # Helper method specifically for treatments data
  def parse_treatments_param(param)
    return [] if param.blank?
    return param if param.is_a?(Array) # Already parsed

    JSON.parse(param)
  rescue JSON::ParserError => e
    []
  end
end
