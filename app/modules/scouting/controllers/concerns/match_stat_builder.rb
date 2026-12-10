# frozen_string_literal: true

module Scouting
  module Controllers
    module Concerns
      # Builds match stat hashes for scouting player match history responses
      module MatchStatBuilder
        extend ActiveSupport::Concern

        private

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
          build_economy_metrics(stat).merge(build_contribution_metrics(stat))
        end

        def build_economy_metrics(stat)
          {
            cs: stat.cs.to_i,
            cs_per_min: (stat.cs_per_min || 0).round(1),
            damage_dealt: stat.damage_dealt_total.to_i,
            damage_taken: stat.damage_taken.to_i,
            gold_earned: stat.gold_earned.to_i,
            gold_per_min: (stat.gold_per_min || 0).round(0),
            vision_score: stat.vision_score.to_i
          }
        end

        def build_contribution_metrics(stat)
          {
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
      end
    end
  end
end
