Rails.application.routes.draw do
  # Authentication routes
  resource :session
  resource :sub_user_session, only: [ :create, :destroy ]
  resources :passwords, param: :token
  resources :registrations, only: [:new, :create]

  # Xero OAuth routes - MOVED BEFORE magic_link route
  get '/auth/xero', to: 'xero_auth#authorize'
  get '/auth/xero/callback', to: 'xero_auth#callback'
  get '/test_xero_api', to: 'xero_auth#test_api'

  # Magic link route - AFTER Xero routes
  get '/auth/:token', to: 'sessions#magic_link', as: :magic_link

  resources :parts do
    member do
      patch :toggle_enabled
      patch :toggle_aerospace_defense
      post :insert_operation
      patch :reorder_operation
      delete :delete_operation
      patch :update_locked_operation
      get :search_operations
      post  :request_route_check
      patch :accept_route_check
      patch :dismiss_route_check
      # Alternate routes: a library op that may be run INSTEAD of a locked op
      # (same hard anodise, different vat). Position rides as a path segment
      # so the autocomplete's ?q= stays clean.
      get 'search_alternates/:position', action: :search_alternates, as: :search_alternates
      post :add_alternate
      delete :remove_alternate
      patch :update_alternate
      get :copy_operations
      post :upload_file
      delete 'delete_file/:index', action: :delete_file, as: :delete_file
      get 'download_file/:index', action: :download_file, as: :download_file
    end
    collection do
      get :search
      get :search_all_parts
      # Operations endpoints for the complex treatment form
      post :filter_operations
      post :operation_details
      post :preview_operations
    end
  end

  # REMOVED: Part Processing Instructions routes - functionality merged into parts
  # Redirect old PPI routes to parts for any bookmarks/links
  get '/ppis', to: redirect('/parts')
  get '/ppis/new', to: redirect('/parts/new')
  get '/ppis/:id', to: redirect { |params, request| "/parts/#{params[:id]}" }
  get '/ppis/:id/edit', to: redirect { |params, request| "/parts/#{params[:id]}/edit" }

  # Legacy operations endpoints - redirect to parts
  post '/operations/filter', to: 'parts#filter_operations'
  post '/operations/details', to: 'parts#operation_details'
  post '/operations/preview_with_auto_ops', to: 'parts#preview_operations'

  # 2. Customer Orders - Booking in orders
  resources :customer_orders do
    member do
      patch :void
      patch :invoice_to_date
      get   :release, action: :new_bookout  # bulk release form: one row per WO
      post  :bookout                        # creates the release notes
      get   :collection_pack  # advice note + every CofC, one compiled PDF
    end
    collection do
      get :search_customers
    end

  # 3. Works Orders nested under customer orders for creation flow
  resources :works_orders, only: [:new, :create], shallow: true
  end

  # 3. Works Orders routes (main CRUD) - Updated to reference parts directly
  resources :works_orders, except: [:new, :create] do
    member do
      get :route_card
      patch :set_home_shop
      patch :sign_off_operation
      patch :undo_sign_off
      patch :save_ocv
      patch :save_batch_plan
      patch :set_batch_count
      patch :add_batch
      patch :set_batch_qty
      delete :delete_batch
      patch :add_operation_note
      patch :choose_alternate
      patch :discard_process_record
      patch :add_fork
      patch :remove_fork
      patch :void
      patch :unvoid
      patch :invoice_to_date
    end

    # 5. Release Notes nested under works orders
    resources :release_notes, except: [:index] do
      member do
        patch :void
        get :pdf
      end
    end

    # Promises - "n parts by <date>" - made on the WO page, withdrawn by id
    resources :promises, only: [:create], shallow: true do
      member { patch :cancel }
    end
  end

  # 3.5 Process groups - several works orders sharing one process record
  # (one tank load, one sign-off). Created from the customer order page;
  # top-level because a group spans works orders and belongs to none of them.
  resources :process_groups, only: [:create] do
    member do
      patch :add_works_order
      patch :remove_works_order
      delete :ungroup
    end
  end

  # 5. Release Notes (standalone routes for management) - PDFs for delivery docs
  resources :release_notes, only: [:index, :show, :edit, :update] do
    member do
      patch :void
      get :pdf              # Customer delivery/collection documentation
    end

    # Nested route for creating NCRs from release notes
    resources :external_ncrs, only: [:new, :create], shallow: true
  end

  # 5.5 External NCRs - can be created from release notes
  resources :external_ncrs do
    member do
      patch :advance_status
      get :download_document
      get :response_pdf
    end
    collection do
      get :search_release_notes
      get :release_note_details
    end
    resources :documents, only: [:create, :destroy], controller: 'external_ncr_documents' do
      member { get :download }
    end
    # Internal, timestamped background notes — never on the response PDF
    resources :notes, only: [:create, :destroy], controller: 'external_ncr_notes'
  end

  # 6. Invoice routes (PDFs handled by Xero)
  resources :invoices do
    member do
      patch :void
    end

    collection do
      get :new_manual       # For creating manual invoices
      post :create_manual
      post :create_from_release_notes # Bulk invoice creation
      post :push_selected_to_xero     # Bulk push selected invoices to Xero
    end

    # Invoice items for partial invoicing
    resources :invoice_items, except: [:index, :show]
  end

  # Quotes — raised by the assistant (QuoteService), emailed to the enquirer
  resources :quotes, only: [:index, :show, :new, :edit, :create] do
    member do
      get   :build      # workbench: review/edit the assistant's proposal
      post  :rerun      # re-run the assistant with answers/edits
      post  :finalise   # create parts + items from the reviewed form
      post  :send_email
      patch :update_status
    end
  end

  # Xero invoice sync routes
  resources :xero_invoices, only: [] do
    member do
      post :push_single, path: 'push'
      post :sync_status
    end

    collection do
      post :push_batch, path: 'push_batch'
    end
  end

  # Reference data management routes
  resources :organizations, only: [:index, :show, :edit, :update] do
    collection do
      post :sync_from_xero
    end

    # Nested buyers management
    resources :buyers do
      member do
        patch :toggle_enabled
      end
    end
  end

  # Reporting and dashboard routes
  namespace :reports do
    get :works_orders
    get :release_notes
    get :invoicing
    get :customer_summary
  end

# Skipton Export Tool
  resources :skipton_exports, only: [:index, :create]

  # Skipton Customer Mappings (single-page admin)
  resources :skipton_mappings,
            only: [:create, :destroy],
            path: 'skipton/mappings'

  # Batch create mappings (from inline form on export page)
  post 'skipton/mappings/batch',
       to: 'skipton_mappings#batch_create',
       as: :batch_create_skipton_mappings

  # Specifications routes
  resources :specifications do
    member do
      get :download_document
      patch :archive
      patch :unarchive
    end
  end

  # API routes for AJAX functionality - Updated to use parts
  namespace :api do
    namespace :v1 do
      resources :parts, only: [:index, :show] do
        collection do
          get :search
        end
      end

      # REMOVED: PPIs API routes - functionality moved to parts
      resources :customer_orders, only: [:index, :show]
    end
  end

  resources :additional_charge_presets, except: [:show] do
    member do
      patch :toggle_enabled
    end
  end

  resources :quality_documents do
    member do
      get :show_pdf
    end
  end

  # Health check route
  get "up" => "rails/health#show", as: :rails_health_check

  # PWA routes
  get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  # AI Assistant
  post '/ai_assistant/chat', to: 'ai_assistant#chat'
  get  '/ai_assistant/status/:id', to: 'ai_assistant#status', as: :ai_assistant_status

  # orders@ PO intake — Mailgun store-and-notify webhook (signed; no session)
  namespace :inbound do
    post 'purchase_orders', to: 'purchase_orders#create'
  end

  # Root route - Dashboard for authenticated users, login for unauthenticated
  root "dashboard#index"

  # Vat Stations
  get "vat-station", to: "vat_station#show", as: :vat_station

  # Shop-floor section boards (ENP, anodisers, jiggers, Factory 2, contract review)
  get "sections/:section", to: "sections#show", as: :section,
      constraints: { section: Regexp.union(ShopSectionBoard::SECTIONS.keys) }

  # Artifacts management
  get 'artifacts', to: 'artifacts#index'
end
