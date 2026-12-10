# frozen_string_literal: true

class AddPlatformAdminToUsers < ActiveRecord::Migration[7.2]
  def change
    add_column :users, :platform_admin, :boolean, default: false, null: false
  end
end
