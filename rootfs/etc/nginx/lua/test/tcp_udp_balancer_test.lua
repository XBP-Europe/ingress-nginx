local cjson = require("cjson.safe")

describe("TCP/UDP balancer", function()
  local tcp_udp_balancer
  local configuration_data = ngx.shared.tcp_udp_configuration_data

  local function set_backends(list, synced_at)
    configuration_data:set("backends", cjson.encode(list))
    configuration_data:set("raw_backends_last_synced_at", synced_at)
  end

  after_each(function()
    configuration_data:delete("backends")
    configuration_data:delete("raw_backends_last_synced_at")
  end)

  describe("a backend that is no longer of type ExternalName", function()
    -- A backend keeps its name when its ExternalName service changes its type. Within
    -- BACKENDS_FORCE_SYNC_INTERVAL and without new data, sync_backends syncs only its copies of the ExternalName
    -- backends, resolved again: a copy kept after the change brings the former name's addresses back.
    local name = "tcp-external-name-sync-5432"
    local external = {
      name = name, port = "5432", service = { spec = { ["type"] = "ExternalName" } },
      endpoints = { { address = "tcp-external-name-sync.example", port = "5432", maxFails = 0, failTimeout = 0 } },
    }
    local now

    before_each(function()
      package.loaded["balancer.round_robin"] = nil
      package.loaded["tcp_udp_balancer"] = nil
      tcp_udp_balancer = require("tcp_udp_balancer")
      helpers.mock_resty_dns_query(nil, { { name = "tcp-external-name-sync.example", address = "192.0.2.1", ttl = 3600 } })
      ngx.update_time()
      now = ngx.time()
      set_backends({ external }, now)
      tcp_udp_balancer.sync_backends()   -- new data: the balancer, and the copy of the ExternalName backend
      tcp_udp_balancer.sync_backends()   -- no new data: the copy, resolved
      assert.are.equal("192.0.2.1:5432", tcp_udp_balancer.get_balancer_by_upstream_name(name):balance())
    end)

    it("keeps the endpoints of its new service type", function()
      set_backends({ {
        name = name, port = "5432", service = { spec = { ["type"] = "ClusterIP" } },
        endpoints = { { address = "10.0.0.5", port = "5432", maxFails = 0, failTimeout = 0 } },
      } }, now + 1)
      tcp_udp_balancer.sync_backends()   -- new data: the ClusterIP endpoints
      assert.are.equal("10.0.0.5:5432", tcp_udp_balancer.get_balancer_by_upstream_name(name):balance())
      tcp_udp_balancer.sync_backends()   -- no new data: only the ExternalName copies are synced
      assert.are.equal("10.0.0.5:5432", tcp_udp_balancer.get_balancer_by_upstream_name(name):balance())
    end)

    it("does not get the old name back from a sync that waited for DNS", function()
      -- a sync of the copy waits for the DNS server while a newer sync applies the new service type
      local race = "tcp-external-name-race-5432"
      set_backends({ {
        name = race, port = "5432", service = { spec = { ["type"] = "ExternalName" } },
        endpoints = { { address = "tcp-external-name-race.example", port = "5432", maxFails = 0, failTimeout = 0 } },
      } }, now + 1)
      tcp_udp_balancer.sync_backends()   -- new data: the balancer and the copy, not resolved yet
      local newer = false
      helpers.mock_resty_dns_query_during({ { name = "tcp-external-name-race.example", address = "192.0.2.2", ttl = 3600 } },
        function()
          set_backends({ {
            name = race, port = "5432", service = { spec = { ["type"] = "ClusterIP" } },
            endpoints = { { address = "10.0.0.6", port = "5432", maxFails = 0, failTimeout = 0 } },
          } }, now + 2)
          tcp_udp_balancer.sync_backends()   -- the newer sync, with the new data
          newer = true
        end)
      tcp_udp_balancer.sync_backends()   -- no new data: the copy, whose DNS query runs the newer sync
      helpers.unmock_resty_dns()
      assert.is_true(newer)
      assert.are.equal("10.0.0.6:5432", tcp_udp_balancer.get_balancer_by_upstream_name(race):balance())
    end)
  end)
end)
