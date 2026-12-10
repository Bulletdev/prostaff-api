# frozen_string_literal: true

module Scouting
  module Controllers
    # Scouting Players Controller
    # Manages GLOBAL scouting targets and org-specific watchlists
    class PlayersController < Api::V1::BaseController
      include MetaIntelligence::OeStatSerializable

      before_action :set_scouting_target,
                    only: %i[show update destroy sync import_to_roster
                             competitive_profile oe_history matches]
      before_action :require_management!, only: %i[import_to_roster]

      # GET /api/v1/scouting/players
      # Returns global scouting targets with optional watchlist filtering
      def index
        # Start with global scouting targets
        targets = ScoutingTarget.all

        # Filter by watchlist if requested
        if params[:my_watchlist] == 'true'
          targets = targets.joins(:scouting_watchlists)
                           .where(scouting_watchlists: { organization_id: current_organization.id })
        end

        # Apply global filters
        targets = apply_filters(targets)
        targets = apply_sorting(targets)

        result = paginate(targets)

        # Load only this org's watchlists for the paginated targets in one query
        org_watchlists = current_organization.scouting_watchlists
                                             .where(scouting_target_id: result[:data].map(&:id))
                                             .index_by(&:scouting_target_id)

        # Serialize with watchlist context
        players_data = result[:data].map do |target|
          watchlist = org_watchlists[target.id]
          JSON.parse(ScoutingTargetSerializer.render(target, watchlist: watchlist))
        end

        render_success({
                         players: players_data,
                         total: result[:pagination][:total_count],
                         page: result[:pagination][:current_page],
                         per_page: result[:pagination][:per_page],
                         total_pages: result[:pagination][:total_pages]
                       })
      end

      # GET /api/v1/scouting/players/:id
      def show
        watchlist = @target.scouting_watchlists.find_by(organization: current_organization)
        oe_stat   = OePlayerLookupService.latest_stats(@target.professional_name)

        render_success({
                         scouting_target: JSON.parse(
                           ScoutingTargetSerializer.render(@target, watchlist: watchlist)
                         ),
                         oe_stats: serialize_oe_player_stat(oe_stat)
                       })
      end

      # POST /api/v1/scouting/players
      # Creates/finds global target and adds to org watchlist
      def create
        target = nil
        ActiveRecord::Base.transaction do
          target = find_or_create_target!
          watchlist = create_watchlist_for(target)
          log_user_action(action: 'create', entity_type: 'ScoutingWatchlist',
                          entity_id: watchlist.id, new_values: watchlist.attributes)
          render_created(
            { scouting_target: JSON.parse(ScoutingTargetSerializer.render(target, watchlist: watchlist)) },
            message: 'Scouting target added successfully'
          )
        end
        MetaIntelligence::EnrichScoutingTargetWithOeJob.perform_later(target.id) if target&.professional_name.present?
      rescue ActiveRecord::RecordInvalid => e
        render_error(
          message: 'Failed to add scouting target',
          code: 'VALIDATION_ERROR',
          status: :unprocessable_entity,
          details: e.record.errors.as_json
        )
      end

      # PATCH /api/v1/scouting/players/:id
      # Updates watchlist data for any org. Global target fields require the
      # target to be on the caller's watchlist (prevents cross-org modification).
      def update
        ActiveRecord::Base.transaction do
          tp = target_params.to_h
          if tp.any?
            unless @target.scouting_watchlists.exists?(organization: current_organization)
              return render_error(
                message: 'You can only modify targets on your watchlist',
                code: 'FORBIDDEN',
                status: :forbidden
              )
            end
            @target.update!(tp)
          end
          update_watchlist_if_params_present
          render_updated(serialized_target_response)
        end
      rescue ActiveRecord::RecordInvalid => e
        render_error(
          message: 'Failed to update scouting target',
          code: 'VALIDATION_ERROR',
          status: :unprocessable_entity,
          details: e.record.errors.as_json
        )
      end

      # DELETE /api/v1/scouting/players/:id
      # Removes from org's watchlist (doesn't delete global target)
      def destroy
        watchlist = @target.scouting_watchlists.find_by(organization: current_organization)

        return render_error(message: 'Not in your watchlist', code: 'NOT_FOUND', status: :not_found) unless watchlist

        watchlist.destroy
        log_user_action(action: 'delete', entity_type: 'ScoutingWatchlist',
                        entity_id: watchlist.id, old_values: watchlist.attributes)
        render_deleted(message: 'Removed from watchlist')
      end

      # POST /api/v1/scouting/players/:id/import_to_roster
      # Hires the scouting target directly to the roster and removes them from scouting
      def import_to_roster
        result = RosterManagementService.hire_from_scouting(
          scouting_target: @target,
          organization: current_organization,
          contract_start: params[:contract_start].present? ? Date.parse(params[:contract_start]) : nil,
          contract_end: params[:contract_end].present? ? Date.parse(params[:contract_end]) : nil,
          salary: params[:salary]&.to_d,
          jersey_number: params[:jersey_number]&.to_i,
          line: params[:line],
          current_user: current_user
        )

        if result[:success]
          render_created(
            { player: PlayerSerializer.render_as_hash(result[:player]) },
            message: result[:message]
          )
        else
          render_error(message: result[:error], code: result[:code], status: :unprocessable_entity)
        end
      rescue ArgumentError
        render_error(message: 'Invalid date format. Use YYYY-MM-DD', code: 'INVALID_DATE_FORMAT',
                     status: :unprocessable_entity)
      end

      # GET /api/v1/scouting/players/:id/competitive_profile
      # Returns historical competitive profile from Elasticsearch.
      # Requires `professional_name` to be set on the scouting target.
      # The join key to ES is professional_name (Leaguepedia tournament IGN),
      # NOT summoner_name (current Riot ID, which diverges from historical names).
      def competitive_profile
        result = CompetitiveProfileService.new(
          player: @target,
          league: params[:league],
          min_year: params[:min_year]&.to_i,
          min_games: params[:min_games]&.to_i || 3
        ).call

        if result[:error]
          status_map = {
            'no_professional_name' => :unprocessable_entity,
            'player_not_found_in_es' => :not_found,
            'scraper_unavailable' => :service_unavailable
          }
          code_map = {
            'no_professional_name' => 'NO_PROFESSIONAL_NAME',
            'player_not_found_in_es' => 'NOT_FOUND',
            'scraper_unavailable' => 'SCRAPER_UNAVAILABLE'
          }
          return render_error(
            message: result[:error],
            code: code_map.fetch(result[:error], 'COMPETITIVE_PROFILE_ERROR'),
            status: status_map.fetch(result[:error], :unprocessable_entity)
          )
        end

        render_success({ competitive_profile: result })
      end

      # GET /api/v1/scouting/players/:id/oe_history
      # Returns all Oracle's Elixir tournament splits for this player, most recent first.
      def oe_history
        unless @target.professional_name.present?
          return render_error(
            message: 'No professional name set on this target',
            code: 'NO_PROFESSIONAL_NAME',
            status: :unprocessable_entity
          )
        end

        splits = OePlayerLookupService.history(@target.professional_name)

        render_success({
                         player_name: @target.professional_name,
                         splits: splits.map { |s| serialize_oe_player_stat(s) }
                       })
      end

      def sync
        unless @target.riot_puuid.present?
          return render_error(
            message: 'Cannot sync player without Riot PUUID',
            code: 'MISSING_PUUID',
            status: :unprocessable_entity
          )
        end

        perform_sync_from_riot
      rescue RiotApiService::NotFoundError
        render_error(message: 'Player not found in Riot API', code: 'PLAYER_NOT_FOUND', status: :not_found)
      rescue RiotApiService::RiotApiError => e
        render_error(message: "Failed to sync player data: #{e.message}", code: 'RIOT_API_ERROR',
                     status: :service_unavailable)
      end

      # GET /api/v1/scouting/players/:id/matches
      # Returns recent PlayerMatchStat records for this scouting target.
      # Looks up the player via riot_puuid. Returns empty array if no match data exists.
      def matches
        unless @target.riot_puuid.present?
          return render_success({ matches: [], message: 'No Riot PUUID available for this player' })
        end

        player = Player.unscoped.find_by(riot_puuid: @target.riot_puuid)

        return render_success({ matches: [], message: 'No match data found for this player' }) unless player

        limit = [(params[:limit] || 20).to_i, 50].min
        stats = PlayerMatchStat.where(player: player)
                               .joins(:match)
                               .order('matches.game_start DESC')
                               .limit(limit)
                               .to_a
                               .select { |s| s.match.present? }

        riot_service = RiotCdnService.new

        render_success({
                         matches: stats.map { |stat| build_match_entry(stat, riot_service) },
                         player_name: @target.summoner_name,
                         total: stats.size
                       })
      rescue StandardError => e
        Rails.logger.error("[SCOUTING] Error in scouting/players#matches: #{e.message}")
        render_error(message: 'Failed to load match data', code: 'INTERNAL_ERROR',
                     status: :internal_server_error)
      end

      # Ordered list of tiers from lowest to highest for peak comparison.
      TIER_ORDER = %w[IRON BRONZE SILVER GOLD PLATINUM EMERALD DIAMOND MASTER GRANDMASTER CHALLENGER].freeze

      private

      def require_management!
        return if %w[admin owner].include?(current_user.role)

        render_error(
          message: 'Only owners and admins can import players to the roster',
          code: 'FORBIDDEN',
          status: :forbidden
        )
      end

      def create_watchlist_for(target)
        target.scouting_watchlists.create!(
          organization: current_organization,
          added_by: current_user,
          priority: watchlist_params[:priority] || 'medium',
          status: watchlist_params[:status] || 'watching',
          notes: watchlist_params[:notes],
          assigned_to_id: watchlist_params[:assigned_to_id]
        )
      end

      def update_watchlist_if_params_present
        wp = watchlist_params.to_h
        wp = scouting_target_watchlist_params.to_h if wp.empty?
        return if wp.empty?

        watchlist = @target.scouting_watchlists.find_or_create_by!(organization: current_organization) do |w|
          w.added_by = current_user
        end
        old_values = watchlist.attributes.dup
        watchlist.update!(wp)
        log_user_action(action: 'update', entity_type: 'ScoutingWatchlist',
                        entity_id: watchlist.id, old_values: old_values, new_values: watchlist.attributes)
      end

      def serialized_target_response
        watchlist = @target.scouting_watchlists.find_by(organization: current_organization)
        { scouting_target: JSON.parse(ScoutingTargetSerializer.render(@target, watchlist: watchlist)) }
      end

      def perform_sync_from_riot
        riot_service = RiotApiService.new
        region = @target.region

        # Get account info for name (Riot API no longer returns name in summoner endpoint)
        account_data = riot_service.get_account_by_puuid(puuid: @target.riot_puuid, region: region)
        riot_service.get_summoner_by_puuid(puuid: @target.riot_puuid, region: region)
        # Use PUUID to get league entries (Riot API no longer returns summoner_id)
        league_data = riot_service.get_league_entries_by_puuid(puuid: @target.riot_puuid, region: region)
        mastery_data = riot_service.get_champion_mastery(puuid: @target.riot_puuid, region: region)

        pool = extract_champion_pool(mastery_data)
        perf = PerformanceAggregator.new(riot_service: riot_service)
                                    .call(puuid: @target.riot_puuid, region: region) ||
               @target.recent_performance || {}
        tier = league_data[:solo_queue]&.dig(:tier) || @target.current_tier
        lp   = league_data[:solo_queue]&.dig(:lp)
        strengths = derive_strengths(perf, pool, @target.role, tier)
        weaknesses = derive_weaknesses(perf, pool, @target.role, tier)

        new_peak_tier, new_peak_rank = resolve_peak(
          current_tier: tier,
          current_lp: lp,
          stored_peak_tier: @target.peak_tier,
          stored_peak_rank: @target.peak_rank
        )

        @target.update!(
          summoner_name: "#{account_data[:game_name]}##{account_data[:tag_line]}",
          current_tier: tier,
          current_rank: league_data[:solo_queue]&.dig(:rank),
          current_lp: lp,
          peak_tier: new_peak_tier,
          peak_rank: new_peak_rank,
          champion_pool: pool,
          recent_performance: perf,
          performance_trend: calculate_performance_trend(league_data),
          strengths: strengths,
          weaknesses: weaknesses,
          last_api_sync_at: Time.current
        )

        SeasonHistoryUpdater.call(target: @target, league_data: league_data)

        watchlist = @target.scouting_watchlists.find_by(organization: current_organization)
        render_success(
          { scouting_target: JSON.parse(ScoutingTargetSerializer.render(@target, watchlist: watchlist)) },
          message: 'Player data synced successfully'
        )
      end

      def find_or_create_target!
        target = if scouting_target_params[:riot_puuid].present?
                   # Find by PUUID (global uniqueness)
                   ScoutingTarget.find_or_initialize_by(riot_puuid: scouting_target_params[:riot_puuid])
                 else
                   # Create new without PUUID
                   ScoutingTarget.new
                 end

        target.assign_attributes(scouting_target_params)
        target.save!
        target
      end

      def apply_filters(targets)
        targets = apply_basic_filters(targets)
        targets = apply_age_range_filter(targets)
        targets = apply_rank_range_filter(targets)
        apply_search_filter(targets)
      end

      def apply_basic_filters(targets)
        targets = apply_role_filter(targets)
        targets = apply_status_filter(targets)
        targets = targets.by_region(params[:region]) if params[:region].present?
        apply_watchlist_filters(targets)
      end

      def apply_role_filter(targets)
        return targets unless params[:role].present?

        # role param is comma-separated lowercase: "mid,top" -> ["mid", "top"]
        roles = params[:role].split(',').map(&:strip).reject(&:blank?)
        roles.any? ? targets.by_role(roles) : targets
      end

      def apply_status_filter(targets)
        if params[:status].present?
          targets.by_status(params[:status])
        else
          targets.where.not(status: 'signed')
        end
      end

      def apply_watchlist_filters(targets)
        return targets unless params[:my_watchlist] == 'true'

        targets = targets.where(scouting_watchlists: { priority: params[:priority] }) if params[:priority].present?
        if params[:assigned_to_id].present?
          targets = targets.where(scouting_watchlists: { assigned_to_id: params[:assigned_to_id] })
        end
        targets
      end

      def apply_age_range_filter(targets)
        min_age = params[:age_min].presence&.to_i
        max_age = params[:age_max].presence&.to_i
        return targets unless min_age && max_age

        targets.where(age: min_age..max_age)
      end

      def apply_rank_range_filter(targets)
        min_lp = params[:lp_min].presence&.to_i
        max_lp = params[:lp_max].presence&.to_i
        return targets unless min_lp || max_lp

        targets = targets.where('current_lp >= ?', min_lp) if min_lp
        targets = targets.where('current_lp <= ?', max_lp) if max_lp
        targets
      end

      def apply_search_filter(targets)
        return targets unless params[:search].present?

        meili = SearchService.scope(ScoutingTarget, query: params[:search])
        return meili if meili

        # Fallback to SQL when Meilisearch is unavailable
        search_term = "%#{params[:search]}%"
        targets.where('summoner_name ILIKE ? OR real_name ILIKE ?', search_term, search_term)
      end

      def apply_sorting(targets)
        sort_by, sort_order = validate_sort_params

        case sort_by
        when 'rank'
          apply_rank_sorting(targets, sort_order)
        when 'winrate'
          apply_winrate_sorting(targets, sort_order)
        else
          targets.order(sort_by => sort_order)
        end
      end

      def validate_sort_params
        allowed_sort_fields = %w[created_at updated_at summoner_name current_tier priority status role region age rank
                                 winrate]
        allowed_sort_orders = %w[asc desc]

        sort_by = allowed_sort_fields.include?(params[:sort_by]) ? params[:sort_by] : 'created_at'
        sort_order = if allowed_sort_orders.include?(params[:sort_order]&.downcase)
                       params[:sort_order].downcase
                     else
                       'desc'
                     end

        [sort_by, sort_order]
      end

      def apply_rank_sorting(targets, sort_order)
        column = ScoutingTarget.arel_table[:current_lp]
        order_clause = sort_order == 'asc' ? column.asc.nulls_last : column.desc.nulls_last
        targets.order(order_clause)
      end

      def apply_winrate_sorting(targets, sort_order)
        column = ScoutingTarget.arel_table[:performance_trend]
        order_clause = sort_order == 'asc' ? column.asc.nulls_last : column.desc.nulls_last
        targets.order(order_clause)
      end

      def set_scouting_target
        @target = ScoutingTarget.find_by!(id: params[:id])
      end

      def build_match_entry(stat, riot_service)
        build_match_summary(stat)
          .merge(build_combat_stats(stat))
          .merge(build_performance_metrics(stat))
          .merge(build_ward_stats(stat))
          .merge(build_multi_kill_stats(stat))
          .merge(build_match_items_and_runes(stat, riot_service))
      end

      def build_match_summary(stat)
        {
          match_id: stat.match.id,
          game_id: stat.match.riot_match_id,
          date: stat.match.game_start&.strftime('%Y-%m-%d %H:%M'),
          victory: stat.match.victory?,
          game_duration: stat.match.game_duration.to_i,
          champion: stat.champion,
          role: stat.role,
          opponent_champion: stat.opponent_champion
        }
      end

      def build_combat_stats(stat)
        {
          kda: stat.kda_display,
          kda_ratio: (stat.kda_ratio || 0).round(2),
          kills: stat.kills.to_i,
          deaths: stat.deaths.to_i,
          assists: stat.assists.to_i
        }
      end

      def build_performance_metrics(stat)
        {
          cs: stat.cs.to_i,
          cs_per_min: (stat.cs_per_min || 0).round(1),
          damage_dealt: stat.damage_dealt_total.to_i,
          damage_taken: stat.damage_taken.to_i,
          gold_earned: stat.gold_earned.to_i,
          gold_per_min: (stat.gold_per_min || 0).round(0),
          vision_score: stat.vision_score.to_i,
          performance_score: stat.performance_score || 0,
          kill_participation: stat.kill_participation || 0,
          damage_share: stat.damage_share || 0,
          gold_share: stat.gold_share || 0,
          healing_done: stat.healing_done.to_i
        }
      end

      def build_ward_stats(stat)
        {
          wards_placed: stat.wards_placed.to_i,
          wards_destroyed: stat.wards_destroyed.to_i,
          control_wards: stat.control_wards_purchased.to_i
        }
      end

      def build_multi_kill_stats(stat)
        {
          double_kills: stat.double_kills.to_i,
          triple_kills: stat.triple_kills.to_i,
          quadra_kills: stat.quadra_kills.to_i,
          penta_kills: stat.penta_kills.to_i,
          first_blood: stat.first_blood || false,
          first_tower: stat.first_tower || false,
          largest_killing_spree: stat.largest_killing_spree.to_i,
          largest_multi_kill: stat.largest_multi_kill.to_i
        }
      end

      def build_match_items_and_runes(stat, riot_service)
        {
          items: (stat.items || []).map { |id| { id: id, icon_url: riot_service.item_icon_url(id) } },
          runes: (stat.runes || []).map { |id| { id: id, icon_url: riot_service.rune_icon_url(id) } },
          spells: build_spells(stat, riot_service)
        }
      end

      def build_spells(stat, riot_service)
        [
          { name: stat.summoner_spell_1, icon_url: riot_service.spell_icon_url(stat.summoner_spell_1&.to_i) },
          { name: stat.summoner_spell_2, icon_url: riot_service.spell_icon_url(stat.summoner_spell_2&.to_i) }
        ].select { |s| s[:name].present? }
      end

      def scouting_target_params
        # :role is the LoL in-game position (top/jungle/mid/adc/support), not an authorization role.
        # nosemgrep: ruby.lang.security.model-attr-accessible.model-attr-accessible
        params.require(:scouting_target).permit( # NOSONAR
          :summoner_name, :real_name, :professional_name, :role, :region, :nationality,
          :age, :status, :current_team,
          :current_tier, :current_rank, :current_lp,
          :peak_tier, :peak_rank,
          :riot_puuid, :riot_summoner_id,
          :email, :phone, :discord_username, :twitter_handle,
          :notes, :availability, :salary_expectations,
          :performance_trend,
          champion_pool: []
        )
      end

      def watchlist_params
        params.fetch(:watchlist, {}).permit(
          :priority, :status, :notes, :assigned_to_id
        )
      end

      def scouting_target_watchlist_params
        params.fetch(:scouting_target, {}).permit(
          :priority, :status, :notes, :assigned_to_id
        )
      end

      def target_params
        # :role is the LoL in-game position (top/jungle/mid/adc/support), not an authorization role.
        params.fetch(:target, {}).permit( # nosemgrep: ruby.lang.security.model-attr-accessible.model-attr-accessible
          :summoner_name, :real_name, :professional_name, :role, :region, :nationality,
          :age, :status, :current_team,
          :current_tier, :current_rank, :current_lp,
          :peak_tier, :peak_rank,
          :riot_puuid, :riot_summoner_id,
          :email, :phone, :discord_username, :twitter_handle,
          :notes,
          champion_pool: []
        )
      end

      # Returns [peak_tier, peak_rank] — keeps the stored peak unless the current rank is provably higher.
      # Master+ has no divisions so LP is the tiebreaker; below Master, roman numeral rank I > II > III > IV.
      def resolve_peak(current_tier:, stored_peak_tier:, stored_peak_rank:, **)
        return [current_tier, nil] if stored_peak_tier.blank?

        current_idx = TIER_ORDER.index(current_tier&.upcase) || 0
        stored_idx  = TIER_ORDER.index(stored_peak_tier&.upcase) || 0

        return [stored_peak_tier, stored_peak_rank] if current_idx < stored_idx

        if current_idx == stored_idx
          # Same tier — for Master+ LP is the signal but we don't have stored peak LP here,
          # so leave peak unchanged (it was set by a prior sync at equal or higher LP)
          return [stored_peak_tier, stored_peak_rank]
        end

        # current_idx > stored_idx — new tier is strictly higher
        [current_tier, nil]
      end

      # Thresholds calibrated by tier. Mirrors RosterManagementService#tier_thresholds.
      # JSONB from DB returns string keys, so we use with_indifferent_access throughout.
      def tier_thresholds(tier)
        case tier&.upcase
        when 'CHALLENGER', 'GRANDMASTER', 'MASTER'
          { wr_strength: 53, wr_weakness: 49, kda_strength: 4.5, kda_weakness: 3.0,
            cs_strength: 9.0, cs_weakness: 7.5, vision_strength: 45, vision_weakness: 28 }
        when 'DIAMOND', 'EMERALD'
          { wr_strength: 54, wr_weakness: 47, kda_strength: 4.0, kda_weakness: 2.5,
            cs_strength: 8.5, cs_weakness: 7.0, vision_strength: 42, vision_weakness: 24 }
        else
          { wr_strength: 55, wr_weakness: 45, kda_strength: 3.5, kda_weakness: 2.0,
            cs_strength: 8.0, cs_weakness: 6.0, vision_strength: 40, vision_weakness: 20 }
        end
      end

      def derive_strengths(perf, pool, role, tier = nil)
        return [] if perf.blank?

        p = perf.with_indifferent_access
        t = tier_thresholds(tier)
        strengths = []
        strengths << 'Consistency'         if scouting_consistent?(p, t)
        strengths << 'Mechanical skill'    if scouting_skilled?(p, t)
        strengths << 'CS discipline'       if scouting_good_cs?(p, role, t)
        strengths << 'Map awareness'       if scouting_good_vision?(p, role, t)
        strengths << 'Team fighting'       if p[:avg_kill_participation].to_f >= 65.0
        strengths << 'Champion pool depth' if pool.size >= 6
        strengths
      end

      def derive_weaknesses(perf, pool, role, tier = nil)
        return [] if perf.blank?

        p = perf.with_indifferent_access
        t = tier_thresholds(tier)
        [
          ('Inconsistent performance' if scouting_inconsistent?(p, t)),
          ('Death management'         if scouting_poor_kda?(p, t)),
          ('CS discipline'            if scouting_poor_cs?(p, role, t)),
          ('Vision control'           if scouting_poor_vision?(p, role, t)),
          ('Limited champion pool'    if pool.size < 3)
        ].compact
      end

      def non_support?(role)
        role.to_s != 'support'
      end

      def vision_role?(role)
        %w[support jungle].include?(role.to_s)
      end

      def scouting_poor_cs?(perf, role, thresholds)
        non_support?(role) &&
          perf[:avg_cs_per_min].to_f.positive? &&
          perf[:avg_cs_per_min].to_f < thresholds[:cs_weakness]
      end

      def scouting_poor_vision?(perf, role, thresholds)
        vision_role?(role) &&
          perf[:avg_vision_score].to_f.positive? &&
          perf[:avg_vision_score].to_f < thresholds[:vision_weakness]
      end

      def scouting_consistent?(perf, thresholds)
        perf[:win_rate].to_f >= thresholds[:wr_strength]
      end

      def scouting_skilled?(perf, thresholds)
        perf[:avg_kda].to_f >= thresholds[:kda_strength]
      end

      def scouting_good_cs?(perf, role, thresholds)
        non_support?(role) && perf[:avg_cs_per_min].to_f >= thresholds[:cs_strength]
      end

      def scouting_good_vision?(perf, role, thresholds)
        vision_role?(role) && perf[:avg_vision_score].to_f >= thresholds[:vision_strength]
      end

      def scouting_inconsistent?(perf, thresholds)
        perf[:games_played].to_i >= 10 && perf[:win_rate].to_f < thresholds[:wr_weakness]
      end

      def scouting_poor_kda?(perf, thresholds)
        perf[:avg_kda].to_f.positive? && perf[:avg_kda].to_f < thresholds[:kda_weakness]
      end

      # Extract top champions from mastery data using DataDragonService for full champion coverage.
      # Falls back to "Champion_<id>" only when Data Dragon is unreachable.
      def extract_champion_pool(mastery_data)
        return [] if mastery_data.blank?

        id_map = DataDragonService.new.champion_id_map

        mastery_data.first(10).filter_map do |mastery|
          id_map[mastery[:champion_id].to_i]
        end
      end

      # Calculate performance trend based on win/loss ratio
      def calculate_performance_trend(league_data)
        solo_queue = league_data[:solo_queue]
        return 'stable' unless solo_queue

        wins = solo_queue[:wins] || 0
        losses = solo_queue[:losses] || 0
        total_games = wins + losses

        return 'stable' if total_games.zero?

        win_rate = (wins.to_f / total_games * 100).round(2)

        case win_rate
        when 0..45 then 'declining'
        when 45..52 then 'stable'
        else 'improving'
        end
      end
    end
  end
end
