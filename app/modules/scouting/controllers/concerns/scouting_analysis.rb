# frozen_string_literal: true

module Scouting
  module Controllers
    module Concerns
      # Tier-aware scouting strength/weakness analysis and peak rank resolution
      module ScoutingAnalysis
        extend ActiveSupport::Concern

        private

        def resolve_peak(current_tier:, stored_peak_tier:, stored_peak_rank:, **)
          return [current_tier, nil] if stored_peak_tier.blank?

          current_idx = TIER_ORDER.index(current_tier&.upcase) || 0
          stored_idx  = TIER_ORDER.index(stored_peak_tier&.upcase) || 0

          return [stored_peak_tier, stored_peak_rank] if current_idx <= stored_idx

          [current_tier, nil]
        end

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

        def extract_champion_pool(mastery_data)
          return [] if mastery_data.blank?

          id_map = DataDragonService.new.champion_id_map
          mastery_data.first(10).filter_map do |mastery|
            id_map[mastery[:champion_id].to_i]
          end
        end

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
end
