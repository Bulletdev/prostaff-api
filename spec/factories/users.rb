# frozen_string_literal: true

FactoryBot.define do
  factory :user do
    association :organization
    email { Faker::Internet.email }
    password { 'Test123!@#' }
    full_name { Faker::Name.name }
    role { 'analyst' }

    trait :owner do
      role { 'owner' }
    end

    trait :admin do
      role { 'admin' }
    end

    trait :manager do
      role { 'manager' }
    end

    trait :coach do
      role { 'coach' }
    end

    trait :analyst do
      role { 'analyst' }
    end

    trait :viewer do
      role { 'viewer' }
    end

    trait :platform_admin do
      platform_admin { true }
    end
  end
end
