# frozen_string_literal: true

class Admin
  class AppTypeImport
    DEFERRED_ACTION_MAX_PASSES = 100

    @import_depth = 0
    @deferred_actions = {}
    @import_state_mutex = Mutex.new
    @thread_prevent_migrations = {}
    @prevent_migrations = false
    @outermost_prevent_migrations = nil

    attr_accessor :import_results, :admin, :app_type,
                  :config_text, :format, :force_update,
                  :dry_run, :name, :skip_fail,
                  :dyn_cname,
                  :id_list, :found_with_conditions,
                  :config_item, :import_failures,
                  :current_key, :new_id, :dynamic_definitions_pass, :first_pass_changed_items,
                  :dynamic_definition_failed_items, :dynamic_definition_incomplete_items,
                  :dynamic_definition_retry_candidates, :dynamic_definition_retry_failed_items

    DynamicDefinitionKeys = %w[associated_external_identifiers associated_dynamic_models
                               valid_associated_activity_logs].freeze
    MAX_DYNAMIC_DEFINITION_RETRY_PASSES = 5

    #
    # Import an app type configuration from a yaml or json file
    # @param [String] config_text - YAML or JSON text
    # @param [Admin] admin - admin profile performing import
    # @param [String] name - optionally override the name of the app type at import
    # @param [Symbol] format - :json (default), :yaml, :raw (a hash)
    # @param [:force|:changed|nil] force_update - optionally force updated configuration items to current timestamp
    #                                  allowing previously failed imports to be overwritten
    #                                  or set to :changed to update changes, regardless of updated_at timestamp
    # @param [true|nil] dry_run - optionally run the import as a dry run, rolling back any database changes at the
    #                             end. A restart of the server should be forced to ensure consistency of state and DB
    # @return [Array] an array on [app_type, results]
    def self.import_config(config_text, admin,
                           name: nil, format: :json, force_update: nil, dry_run: nil, skip_fail: nil,
                           prevent_migrations: false)
      import_thread = Thread.current
      @import_state_mutex.synchronize do
        @outermost_prevent_migrations = @prevent_migrations if @import_depth.zero?
        @import_depth += 1
        (@thread_prevent_migrations[import_thread] ||= []) << prevent_migrations
        @prevent_migrations = prevent_migrations
      end
      importer = new(config_text, admin,
                     name:,
                     format:,
                     force_update:,
                     dry_run:,
                     skip_fail:)

      importer.do_import_config
    rescue StandardError, FphsException => e
      [importer, e]
    ensure
      finish_import(import_thread)
    end

    def self.import_in_progress?
      @import_state_mutex.synchronize { @import_depth.positive? }
    end

    def self.prevent_migrations?
      @import_state_mutex.synchronize do
        thread_settings = @thread_prevent_migrations[Thread.current]
        if thread_settings&.any?
          thread_settings.last == true
        else
          @prevent_migrations == true
        end
      end
    end

    def self.run_now_or_after_import(key, &action)
      raise ArgumentError, 'A block is required' unless action

      run_now = @import_state_mutex.synchronize do
        if @import_depth.positive?
          # The first block registered for a key wins for the current import.
          @deferred_actions[key] ||= action
          false
        else
          true
        end
      end
      action.call if run_now
    end

    def self.finish_import(import_thread)
      loop do
        outermost = @import_state_mutex.synchronize { @import_depth == 1 }
        if outermost
          drain_deferred_actions
          clear_import_cache
        end

        finish_action = @import_state_mutex.synchronize do
          if @import_depth == 1 && @deferred_actions.any?
            :drain_again
          elsif !outermost && @import_depth == 1
            :retry_as_outermost
          else
            @import_depth -= 1 if @import_depth.positive?
            thread_settings = @thread_prevent_migrations[import_thread]
            thread_settings&.pop
            @thread_prevent_migrations.delete(import_thread) if thread_settings && thread_settings.empty?
            if @import_depth.zero?
              @deferred_actions.clear
              @prevent_migrations = @outermost_prevent_migrations
              @outermost_prevent_migrations = nil
            end
            :finished
          end
        end
        break if finish_action == :finished
      end
    end

    def self.drain_deferred_actions
      passes = 0
      loop do
        actions = @import_state_mutex.synchronize do
          pending = @deferred_actions
          @deferred_actions = {}
          pending
        end
        break if actions.empty?

        passes += 1
        if passes > DEFERRED_ACTION_MAX_PASSES
          Rails.logger.error(
            "Stopped draining deferred app type import actions after #{DEFERRED_ACTION_MAX_PASSES} passes"
          )
          @import_state_mutex.synchronize { @deferred_actions.clear }
          break
        end

        actions.each do |key, deferred_action|
          deferred_action.call
        rescue StandardError, FphsException => e
          Rails.logger.error "Failed deferred app type import action #{key.inspect}: #{e.message}"
        end
      end
    end

    def self.clear_import_cache
      Rails.cache.clear
    rescue StandardError => e
      Rails.logger.error "Failed to clear Rails cache after app type import: #{e.message}"
    end

    #
    # Make a cleaner set of exception message and backtrace strings for display
    # @param [Exception] exception
    # @return [Hash]
    def self.clean_exception(exception)
      {
        'message' => exception.short_string_message,
        'backtrace' => exception.short_string_backtrace
      }
    end

    def initialize(config_text, admin, name: nil, format: :json, force_update: nil, dry_run: nil, skip_fail: nil)
      self.admin = admin
      self.config_text = config_text
      self.format = format
      self.force_update = force_update
      self.dry_run = dry_run
      self.name = name
      self.skip_fail = skip_fail
    end

    def do_import_config
      AppControl.define_models

      self.new_id = nil
      self.import_results = {}
      self.import_failures = {}
      results = { 'failures' => import_failures, 'updates / creations' => import_results }

      begin
        find_or_create

        if skip_fail && !dry_run
          # We can't skip failures if a dry run has been requested, since a transaction is
          # required for the dry run rollback.

          # Run this skip-fail import in a transaction so the lock can be held.
          # Just ignore any exceptions raised, committing the transaction.
          # requires_new ensures that any outer transactions are not rolled back.
          Admin::AppType.transaction(requires_new: true) do
            lock_app_types_table
            import_set
          rescue StandardError, ActiveRecord::Rollback => e
            # Log error but continue
            Rails.logger.warn("App type import error - skip fail and not dry run - : #{e.message}")
          end
        else
          # Fail on first error and rollback, or if a dry run always rollback
          Admin::AppType.transaction do
            lock_app_types_table
            import_set
          end
        end
      rescue ActiveRecord::Rollback
        # Skip rollback
      end

      app_type = Admin::AppType.find(new_id) if new_id
      results.delete 'failures' if import_failures.empty? || !skip_fail

      # Ensure only imported user access controls are retained
      # if the valid_user_access_controls key was actually in the imported file.
      # If it wasn't present, the result was nil and we should skip this, since it
      # indicates we don't want to make any changes
      clean_user_access_controls if import_results['user_access_controls']
      Admin::AppType.reset_memo_associated_items!
      app_type&.reload

      [app_type, results]
    end

    def import_set
      # set the app type to allow automatic migrations to work
      admin.matching_user_app_type = app_type
      # Save, to ensure the default _app_ user access controls are created in the correct app
      admin.matching_user&.save!
      app_type.setup_migrations
      force_report_short_names

      import_config_sub_items 'app_configurations', %w[name role_name]

      # Make two passes at loading general selections, the first time
      # rejecting dynamic items that may not yet be defined
      reject_items = proc { |k, v|
        k == :item_type && v.index(/^(activity_log__|dynamic_model__|external_identifier__)/)
      }
      import_config_sub_items 'associated_general_selections', %w[item_type value],
                              reject: reject_items

      # Import config libraries twice to handle libraries that reference other libraries
      # First pass: import with skip_fail to allow missing library references
      # Second pass: respect user's skip_fail setting to catch genuine errors
      original_skip_fail = skip_fail
      self.skip_fail = true
      import_config_sub_items 'associated_config_libraries', %w[name category format]

      # Second pass with original skip_fail setting
      self.skip_fail = original_skip_fail
      import_config_sub_items 'associated_config_libraries', %w[name category format]

      import_dynamic_definitions_with_retries

      import_config_sub_items 'associated_general_selections', %w[item_type value]

      import_config_sub_items 'associated_item_flag_names', %w[name item_type]

      import_config_sub_items 'associated_reports', %w[short_name item_type]

      import_config_sub_items 'page_layouts', %w[layout_name panel_name]

      import_config_sub_items 'user_roles', ['role_name']

      import_config_sub_items 'role_descriptions', ['role_name', 'role_template']

      import_config_sub_items 'nfs_store_filters', %w[role_name resource_name filter]

      import_config_sub_items 'associated_message_templates',
                              %w[name message_type template_type]

      import_config_sub_items 'associated_protocols', ['name']

      import_config_sub_items 'protocols', ['name']

      import_config_sub_items 'associated_sub_processes', ['name'],
                              filter_on: ['protocol_name']

      import_config_sub_items 'associated_protocol_events', ['name'],
                              filter_on: %w[sub_process_name protocol_name]

      self.id_list = []

      import_config_sub_items 'valid_user_access_controls',
                              %w[resource_type resource_name role_name],
                              add_vals: { allow_bad_resource_name: true },
                              compare_blanks_on: ['role_name'],
                              disable_if_disabled_user: true

      app_type.reload
      self.new_id = app_type.id

      # Rollback if a dry run was requested
      raise ActiveRecord::Rollback if dry_run

      new_id
    end

    # Retry dynamic definitions until dependent tables and reference views are available.
    # Retry passes skip failures inside savepoints; a final caller-controlled pass handles
    # any remaining genuine failures.
    def import_dynamic_definitions_with_retries
      original_skip_fail = skip_fail
      merged_results, pending_items, pending_failed_items = run_first_dynamic_definition_pass
      merged_results = run_dynamic_definition_retry_passes(merged_results, pending_items, pending_failed_items)
      if dynamic_definition_failed_items.present?
        merged_results = run_final_dynamic_definition_pass(merged_results, original_skip_fail)
      end
      publish_dynamic_definition_results(merged_results)
    ensure
      self.skip_fail = original_skip_fail
      self.dynamic_definitions_pass = nil
    end

    def run_first_dynamic_definition_pass
      self.dynamic_definition_failed_items = Set.new.compare_by_identity
      self.first_pass_changed_items = Set.new.compare_by_identity
      self.skip_fail = true
      self.dynamic_definitions_pass = :first
      import_dynamic_definitions

      results = merge_dynamic_definition_results({}, import_results.slice(*DynamicDefinitionKeys))
      clear_dynamic_definition_failures
      pending_items = Set.new.compare_by_identity
      pending_items.merge(dynamic_definition_failed_items)
      pending_items.merge(first_pass_changed_items)
      [results, pending_items, dynamic_definition_failed_items]
    end

    def run_dynamic_definition_retry_passes(results, pending_items, pending_failed_items)
      retry_passes = 0
      while pending_items.any? && retry_passes < MAX_DYNAMIC_DEFINITION_RETRY_PASSES
        self.dynamic_definition_retry_candidates = pending_items
        self.dynamic_definition_retry_failed_items = pending_failed_items
        self.dynamic_definition_failed_items = Set.new.compare_by_identity
        self.dynamic_definition_incomplete_items = Set.new.compare_by_identity
        self.skip_fail = true
        self.dynamic_definitions_pass = :retry
        clear_dynamic_definition_failures
        import_dynamic_definitions
        results = merge_dynamic_definition_results(results, import_results.slice(*DynamicDefinitionKeys))

        next_pending_items = Set.new.compare_by_identity
        next_pending_items.merge(dynamic_definition_failed_items)
        next_pending_items.merge(dynamic_definition_incomplete_items)
        retry_passes += 1

        break if next_pending_items.empty?
        break if (pending_items - next_pending_items).empty?

        pending_items = next_pending_items
        pending_failed_items = dynamic_definition_failed_items
      end
      results
    end

    def run_final_dynamic_definition_pass(results, original_skip_fail)
      self.dynamic_definition_retry_candidates = dynamic_definition_failed_items
      self.dynamic_definition_retry_failed_items = dynamic_definition_failed_items
      self.skip_fail = original_skip_fail
      self.dynamic_definitions_pass = :final
      clear_dynamic_definition_failures
      import_dynamic_definitions
      merge_dynamic_definition_results(results, import_results.slice(*DynamicDefinitionKeys))
    end

    def publish_dynamic_definition_results(results)
      DynamicDefinitionKeys.each do |key|
        import_results[key] = results[key] if results.key?(key)
      end
    end

    def import_dynamic_definitions
      import_config_sub_items 'associated_external_identifiers', ['name']

      import_config_sub_items 'associated_dynamic_models', ['table_name']

      import_config_sub_items 'valid_associated_activity_logs',
                              %w[item_type rec_type process_name]
    end

    #
    # Parse the configuration text
    # @return [Hash]
    def app_type_config
      return @app_type_config if @app_type_config

      case format
      when :json
        config = JSON.parse(config_text)
      when :yaml
        config = YAML.safe_load(config_text, permitted_classes: [Date, Time], permitted_symbols: [])
      when :raw
        config = config_text.deep_stringify_keys
      else
        raise FphsException, 'specify app type import format as one of :json or :yaml'
      end

      @app_type_config = config['app_type']
      raise FphsException, "Incorrect format for configuration format #{format}" unless @app_type_config

      @app_type_config
    end

    #
    # Force update of reports that don't have a short_name (yet)
    def force_report_short_names
      rs = Report.active.where(short_name: nil)
      rs.each do |r|
        r.current_admin = admin
        r.gen_short_name
        r.save!
      end
    end

    #
    # Use within a transation to add an exclusive update lock on the app_types table.
    # Will return immediately with an exception if another transaction has locked the table.
    def lock_app_types_table
      Admin::AppType.connection.execute('LOCK TABLE app_types IN SHARE UPDATE EXCLUSIVE MODE NOWAIT')
    rescue ActiveRecord::LockWaitTimeout
      raise FphsException, 'Cannot import app type - another import is currently in progress'
    end

    #
    # Find or create an app type based on a configuration,
    # matching on the name
    def find_or_create_with_config(a_conf)
      Admin::AppType.find_by(name: a_conf['name']) || Admin::AppType.create!(a_conf)
    end

    def find_or_create
      a_conf = app_type_config.slice('name', 'label', 'default_schema_name')

      # override the name if specified
      a_conf[:current_admin] = admin
      a_conf['name'] = name if name

      dsn = a_conf['default_schema_name']
      unless dsn.nil? || Admin::MigrationGenerator.current_search_paths&.include?(dsn)
        raise FphsException, 'Import of the app requires the FPHS_POSTGRESQL_SCHEMA environment variable ' \
                             "to include the default schema name of the app: #{dsn}"
      end

      self.app_type = find_or_create_with_config(a_conf)

      olat = Settings::OnlyLoadAppTypes
      if olat && !olat.include?(app_type.id)
        raise FphsException, 'Import of the app requires the FPHS_LOAD_APP_TYPES environment variable ' \
                             "to include the new app type ID: #{app_type.id}: " \
                             "FPHS_LOAD_APP_TYPES=#{Settings::OnlyLoadAppTypes.join(',')},#{app_type.id}"
      end

      app_type
    end

    #
    # Import sub items related to the app type. These are all the components that make up an app.
    # Importing will create items that do not yet exist, or update items if they are newer than the existing item.
    # There are two categories of sub items: directly assoicated and not directly associated
    # - directly associated: have an app_type_id specifying absolute ownership by the app through an association
    # - not directly associated: are only related to the app loosely, typically through the presence of user
    #                            access controls referencing the item in the app
    #
    # @param [Hash] app_type_config - the full app type configuration to import the sub item from
    # @param [String] key - the key name from the configuration to import
    # @param [Array{String}] lookup_existing_with_fields - list of fields used to identify if a sub item already exists
    # @param [Proc | nil] reject - optional proc accepting |key, value| arguments that allows items in the
    #                              configuration to be rejected during the import. This allows a sub item of
    #                              to import a subset of its configuration at one stage and the remainder later
    # @param [Hash] add_vals - a hash representing attribute / values to add to every imported item
    # @param [Array[String]] filter_on - list attributes to compare between new and existing items to identify matches
    #                                  - these do not need to exist in the database, and can be methods
    # @param [Array|nil] compare_blanks_on - list fields to compare with (f IS NULL or f = '') as opposed
    #                                        to a direct comparison
    # @param [true|false] disable_if_disabled_user - if true, and the sub item has a user that is disabled then
    #                                                the item will be disabled too
    # @return [Array{Object}] returns an array of the objects representing new and updated sub items
    def import_config_sub_items(key, lookup_existing_with_fields,
                                reject: nil, add_vals: {}, filter_on: nil, compare_blanks_on: nil,
                                disable_if_disabled_user: false)
      results = []
      failures = []
      self.current_key = key
      acs = config_for(key) # app_type_config[key] || app_type_config[orig_name]
      return unless acs

      acs = acs.reject(&reject) if reject
      # Fix missing updated_at values to the epoch so they are always older
      acs.each { |v| v['updated_at'] ||= '1970-01-01T00:00:00Z' }
      # Ensure we apply them in the correct order (although this doesn't account for other types of resource)
      acs.sort! { |a, b| a['updated_at'] <=> b['updated_at'] }
      acs.each do |ci|
        self.config_item = ci
        item_changes = nil
        next if config_item['disabled']
        next if skip_dynamic_definition_retry_candidate?

        user = app_type_item_user(config_item['user_email'])
        next if user == :unknown

        app_type_item = find_app_type_item(lookup_existing_with_fields, filter_on:, compare_blanks_on:)
        next if skip_dynamic_definition_retry_item?(app_type_item)

        new_vals = new_values_from_config(lookup_existing_with_fields, add_vals)
        new_vals[:user] = user if user

        new_vals[:disabled] = true if disable_if_disabled_user && (user&.disabled? || app_type_item&.user&.disabled?)

        begin
          app_type_item, item_changes = create_or_update_import_item(app_type_item, new_vals)
        rescue StandardError, FphsException => e
          fres = identifier_hash(app_type_item, found_with_conditions)
          fres['exception!'] = self.class.clean_exception(e)
          Rails.logger.warn fres
          raise unless skip_fail

          record_dynamic_definition_failure
          failures << fres
        end

        id_list << app_type_item.id if app_type_item && id_list
        record_first_pass_change(item_changes)
        record_dynamic_definition_incomplete(app_type_item)
        results << item_changes if item_changes
      end
      import_failures[key] = failures if failures.present?
      import_results[key] = results
    end

    def skip_dynamic_definition_retry_candidate?
      return false unless %i[retry final].include?(dynamic_definitions_pass)

      !dynamic_definition_retry_candidates.include?(config_item)
    end

    def skip_dynamic_definition_retry_item?(app_type_item)
      return false unless %i[retry final].include?(dynamic_definitions_pass)
      return false if dynamic_definition_retry_failed_items.include?(config_item)

      app_type_item.blank? || !dyn_def_db_not_defined(app_type_item)
    end

    def create_or_update_import_item(app_type_item, new_vals)
      return create_or_update(app_type_item, new_vals) unless %i[first retry].include?(dynamic_definitions_pass)

      dyn_cname.transaction(requires_new: true) do
        create_or_update(app_type_item, new_vals)
      end
    end

    def record_dynamic_definition_failure
      return unless %i[first retry].include?(dynamic_definitions_pass)

      dynamic_definition_failed_items << config_item
    end

    def record_first_pass_change(item_changes)
      return unless item_changes && dynamic_definitions_pass == :first

      first_pass_changed_items << config_item
    end

    def record_dynamic_definition_incomplete(app_type_item)
      return unless dynamic_definitions_pass == :retry && app_type_item.present?
      return unless dyn_def_db_not_defined(app_type_item)

      dynamic_definition_incomplete_items << config_item
    end

    def clear_dynamic_definition_failures
      DynamicDefinitionKeys.each { |key| import_failures.delete(key) }
    end

    def merge_dynamic_definition_results(results, pass_results)
      DynamicDefinitionKeys.each do |key|
        next unless results.key?(key) || pass_results.key?(key)

        entries = results.fetch(key, []) + pass_results.fetch(key, [])
        results[key] = merge_dynamic_definition_result_entries(entries)
      end
      results
    end

    def merge_dynamic_definition_result_entries(entries)
      merged = []
      indexes_by_id = {}
      entries.each do |entry|
        id = dynamic_definition_result_id(entry)
        if id.present? && indexes_by_id.key?(id)
          merged[indexes_by_id[id]] = entry
        else
          indexes_by_id[id] = merged.length if id.present?
          merged << entry
        end
      end
      merged
    end

    def dynamic_definition_result_id(entry)
      return entry.id if entry.respond_to?(:id)

      entry['id'] || entry[:id] if entry.is_a?(Hash)
    end

    #
    # Create a new app type item, or update it based on the required rules
    # @param [ActiveRecord::Model] app_type_item
    # @param [Hash] new_vals
    # @return [Array]
    def create_or_update(app_type_item, new_vals)
      if !app_type_item
        app_type_item = item_changes = dyn_cname.create! new_vals
      elsif app_type_item && (
        app_type_item.updated_at.to_i <= config_item_timestamp.to_i ||
        force_update ||
        dyn_def_db_not_defined(app_type_item)
      )
        dynamic_definition_missing = nil
        # Equal timestamps commonly follow a forced import; only re-save when config values differ.
        if force_update.nil? && app_type_item.updated_at.to_i == config_item_timestamp.to_i
          dynamic_definition_missing = dyn_def_db_not_defined(app_type_item)
          return [app_type_item, nil] if !dynamic_definition_missing &&
                                         config_matches_existing_item?(app_type_item, new_vals)
        end

        if force_update == :force || dynamic_definition_missing ||
           (dynamic_definition_missing.nil? && dyn_def_db_not_defined(app_type_item))
          new_vals['updated_at'] = DateTime.now
        elsif force_update == :changed
        # no change should be made
        else
          new_vals['updated_at'] = config_item_timestamp
        end
        item_changes = update_app_type_item(app_type_item, new_vals)
      end

      [app_type_item, item_changes]
    end

    #
    # Return a timestamp for the config item representing updated_at, created_at or the time now
    # to be used to compare with existing items
    # @return [DateTime]
    def config_item_timestamp
      config_item_updated_at = config_item['updated_at'] || config_item['created_at']
      config_item_updated_at ? Time.parse(config_item_updated_at) : DateTime.now
    end

    #
    # New values to be used to update / create an item, based on the config item
    # @param [Array] lookup_existing_with_fields - fields used to identify existing items
    # @param [Hash] add_vals - additional attributes to add to the result
    # @return [Hash]
    def new_values_from_config(lookup_existing_with_fields, add_vals)
      new_vals = config_item.except('user_email', 'user_id', 'app_type_id', 'admin_id', 'id',
                                    'created_at', 'updated_at',
                                    '_class_name')
      new_vals[:current_admin] = admin
      new_vals.slice(*lookup_existing_with_fields).each { |k, v| new_vals[k] = nil if v.blank? }
      new_vals.merge add_vals
    end

    #
    # Conditions used to lookup existing items
    # @param [Array] lookup_existing_with_fields - fields used to identify existing items
    # @param [Array|nil] compare_blanks_on - list fields to compare with (f IS NULL or f = '') as opposed
    #                                        to a direct comparison
    # @return [Hash] conditions for #where
    def app_type_item_conditions(lookup_existing_with_fields, compare_blanks_on = nil)
      cond = config_item.slice(*lookup_existing_with_fields)
      cond.each do |k, v|
        cmp = nil
        cmp = [nil, ''] if compare_blanks_on&.include?(k)
        cond[k] = cmp if v.blank?
      end
      user = app_type_item_user(config_item['user_email'])
      cond[:user] = user if user
      cond
    end

    #
    # Lookup a user based on a config item user_email (if the existing items have a user_id attribute)
    # If user not found based on the user_email, and the user_email ends in '@template' then create the
    # user and return this instead
    # @param [<Type>] user_email <description>
    # @return [<Type>] <description>
    def app_type_item_user(user_email)
      has_user = dyn_cname.attribute_names.include?('user_id')
      return unless has_user

      # Check if the user exists, based on its email. If not, and the email ends with @template,
      # create a user as a placeholder
      user = Admin::AppType.user_from_email(user_email)
      if user == :unknown && user_email.end_with?('@template')
        user = User.create(email: user_email,
                           first_name: 'template',
                           last_name: 'template',
                           current_admin: admin)
      end

      user
    end

    #
    # Find the app type item that may exist based on the conditions
    # specified in the config item
    # @param [Array] lookup_existing_with_fields - fields used to identify existing items
    # @param [Array] filter_on - optional list of attributes/methods from the config item to refine the filter
    # @param [Array|nil] compare_blanks_on - list fields to compare with (f IS NULL or f = '') as opposed
    #                                        to a direct comparison
    # @return [ActiveRecord::Model]
    def find_app_type_item(lookup_existing_with_fields, filter_on: nil, compare_blanks_on: nil)
      self.found_with_conditions = cond = app_type_item_conditions(lookup_existing_with_fields, compare_blanks_on)
      app_type_item = dyn_cname.where(cond).reorder('').order('disabled asc nulls first, id desc')

      filter = config_item.slice(*filter_on) if filter_on
      app_type_item = filtered_results(app_type_item, filter) if filter
      app_type_item.first
    end

    #
    # Handles filtering of a list of items (either an association scope or direct query scope)
    # This receives the attributes from the current sub item definition as the filter,
    # simply looking within all the possible items passed in to limit the set
    # This allows filtering using attributes or methods, rather just DB columns
    # @param [ActiveRecord::Relation | Array] items - the scope or array to filter
    # @param [Hash] filter - key / value to filter items with
    # @return [Array] filtered items
    def filtered_results(items, filter)
      items.select do |item|
        res = true
        filter.each do |fk, fv|
          item_val = item.send(fk.to_s)
          item_val = nil if item_val.blank?
          fv = nil if fv.blank?
          res &&= (item_val == fv)
        end
        res
      end
    end

    #
    # Update an existing item and return a hash representing the
    # id and key fields for the item, plus any changed attributes.
    # Returns nil if there were no changes.
    # @param [ActiveRecord::Model] app_type_item
    # @param [Hash] new_vals
    # @return [Hash|nil] - changes, with identifiers
    def update_app_type_item(app_type_item, new_vals)
      new_vals.delete 'id'
      new_vals.delete :id
      new_vals['disabled'] = app_type_item.disabled unless app_type_item.disabled

      app_type_item.update! new_vals
      updated_hash(app_type_item, found_with_conditions)
    end

    #
    # The configuration for the current key in the configuration
    # @param [<Type>] key <description>
    # @return [<Type>] <description>
    def config_for(key)
      orig_name = key
      key = key.gsub(/^valid_/, '')

      not_directly_associated = true if key.starts_with? 'associated_'

      self.dyn_cname = nil

      if not_directly_associated
        begin
          self.dyn_cname = Admin::AppType.class_from_name key.sub('associated_', '')
        rescue NameError
          raise
        end
      else
        self.dyn_cname = app_type.send(key)
      end

      app_type_config[key] || app_type_config[orig_name]
    end

    #
    # Provide just details of what has changed when updating the original object
    # @param [ActiveRecord] orig_obj
    # @param [Hash] item_identifiers
    # @return [Hash] of changes
    def updated_hash(orig_obj, item_identifiers)
      # If we have saved any changes, and
      # the attributes changed weren't just updated_at and admin_id,
      # then return the details.
      unless orig_obj.saved_changes? &&
             (orig_obj.previous_changes.keys - %w[updated_at admin_id]).present?
        # Nothing was saved or we only changed the updated_at attribute, so just return
        return
      end

      identifier_hash(orig_obj, item_identifiers)
        .merge('changed attributes (from/to)' => orig_obj.previous_changes.to_h)
    end

    #
    # Prepare a hash identifying the current item
    # @param [ActiveRecord|nil] orig_obj
    # @param [Hash] item_identifiers
    # @return [Hash] of changes
    def identifier_hash(orig_obj, item_identifiers)
      res = {}
      res['id'] = orig_obj.id if orig_obj
      ii_user = item_identifiers['user']
      if ii_user
        item_identifiers['user'] = {
          'id' => ii_user.id,
          'email' => ii_user.email
        }
      end
      res.merge(item_identifiers)
    end

    #
    # If this is dynamic def return true if the underlying table / view is not defined
    # @param [ActiveRecord::Model] app_type_item
    # @return [true|false]
    def dyn_def_db_not_defined(app_type_item)
      return false unless app_type_item.respond_to?(:table_or_view)
      return true unless app_type_item.table_or_view

      %i[retry final].include?(dynamic_definitions_pass) && reference_views_missing?(app_type_item)
    end

    # Reference views can only be created once the referenced definitions exist,
    # so a definition imported before them must be updated again to complete its views.
    def reference_views_missing?(app_type_item)
      return false if app_type_item.disabled || !app_type_item.respond_to?(:reference_views_missing?)

      app_type_item.reference_views_missing?
    rescue StandardError, FphsException => e
      Rails.logger.warn "Failed to check reference views for #{app_type_item.class.name} #{app_type_item.id}: #{e}"
      false
    end

    # Clean up user access controls that are not in the id_list
    # by disabling them.
    # Typically this is done after an import, ensuring that only the
    # imported user access controls are retained, and others that were
    # previously present are disabled.
    def clean_user_access_controls
      inv = app_type.user_access_controls.active.pluck(:id) - id_list

      inv.each do |i|
        el = Admin::UserAccessControl.find(i)
        res = el.disable! admin
        Rails.logger.info "Failed to clean up bad resource UAC: #{i}. #{el.errors.first}" unless res
      end

      app_type.valid_user_access_controls.where(resource_type: :report).each do |u|
        rn = u.resource_name
        next unless rn.present?

        unless rn.include?('_')
          u.update resource_name: Report.resource_name_for_named_report(rn),
                   current_admin: admin
        end
      end
    end

    private

    def config_matches_existing_item?(app_type_item, new_vals)
      columns = app_type_item.class.column_names
      new_vals.all? do |key, value|
        name = key.to_s
        if name == 'user'
          app_type_item.user_id == value&.id
        elsif columns.include?(name)
          value = false if name == 'disabled' && !app_type_item.disabled
          if app_type_item.respond_to?(:clean_options_yaml) &&
             app_type_item.class.respond_to?(:option_configs_attr) &&
             name == app_type_item.class.option_configs_attr.to_s && value.is_a?(String)
            value = value.gsub("\r\n", "\n")
          end
          type = app_type_item.class.type_for_attribute(name)
          type.cast(value) == app_type_item[name]
        else
          true
        end
      rescue StandardError
        false
      end
    rescue StandardError
      false
    end
  end
end
