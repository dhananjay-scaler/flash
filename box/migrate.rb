# flash migrate, run inside a runner fork: schema migrations of the commit the box runs, on its configured database.
# FLASH_MIGRATE = [action, version] is set by control.rb (action and version are validated there).
action, version = FLASH_MIGRATE
conn = ActiveRecord::Base.connection
ctx = conn.migration_context
cfg = conn.instance_variable_get(:@config) || {}
done = ctx.get_all_versions
pending = ctx.migrations.reject { |m| done.include?(m.version) }
puts "database #{cfg[:database]} on #{cfg[:host].to_s.split('.').first}: schema #{ctx.current_version}, #{pending.size} pending"

case action
when 'status'
  pending.each { |m| puts "  #{m.version} #{m.name}  #{m.filename.sub("#{Rails.root}/", '')}" }
when 'preview'
  # The fork exits after this, so the patched connection never serves anything else.
  real = conn.method(:execute)
  conn.define_singleton_method(:execute) do |sql, name = nil|
    next real.call(sql, name) if sql =~ /\A\s*(SELECT|SHOW|DESCRIBE|DESC|EXPLAIN|SET\s)/i
    puts "#{sql.strip};" unless sql =~ /\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i
  end
  ActiveRecord::Migration.verbose = false
  pending.each do |m|
    puts "-- #{m.version} #{m.name}"
    begin
      m.migrate(:up)
    rescue StandardError => e
      puts "-- preview stopped here (needs real data or results): #{e.class}: #{e.message[0, 200]}"
    end
  end
  puts '-- preview only: nothing was applied'
when 'up'
  ctx.migrate
  puts "applied; schema now #{ctx.current_version}"
when 'down'
  ctx.run(:down, version.to_i)
  puts "rolled back #{version}; schema now #{ctx.current_version}"
end
puts 'FLASH_MIGRATE_OK' # control.rb strips this; its absence means the run raised
