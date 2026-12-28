top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.temporal = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      postgresqlFixture,
      ...
    }: let
      worker = "77a000000002";
      client = nodes.alpha.system.services.dispatch.idr.temporal-client.orders;
      cli = lib.getExe' pkgs.pkgsLinux.temporal-cli "temporal";
      rpc = lib.getExe pkgs.pkgsLinux.grpcurl;
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "temporal";
      defaults.system.services.temporal.idr.temporal = {
        clients.orders = {
          meshId = worker;
          inherit (postgresqlFixture) psk;
          namespace = "orders";
        };
        provision = {
          interval = 5;
          namespaces.orders = {
            retention = "72h";
            description = "fulfillment";
            searchAttributes.OrderId = "Keyword";
          };
        };
      };
      nodes.alpha = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        system.services.dispatch = {
          imports = [
            postgresqlFixture.client
            nodes.beta.system.services.temporal.idr.temporal.clients.orders.module
          ];
          idr.mesh.id = worker;
        };
        specialisation.updated.configuration.system.services.temporal.idr.temporal = {
          dynamicConfig."limit.blobSize.error" = [
            {
              constraints.namespace = "orders";
              value = 3145728;
            }
          ];
          provision.namespaces.orders.retention = lib.mkForce "96h";
        };
      };

      testScript = ''
        ${meshFixture.script}
        import shlex
        from datetime import timedelta

        endpoint = "${client.address}"
        namespace = "${client.namespace}"

        def temporal(command, address=endpoint):
            return inside(
                f"${cli} --address '{address}' --namespace {namespace} --output json --command-timeout 10s {command}",
                "dispatch",
            )

        def cluster(size):
            command = inside(
                "${rpc} -plaintext -max-time 8 ${client.address} temporal.server.api.adminservice.v1.AdminService/DescribeCluster",
                "dispatch",
            )
            return alpha.wait_until_succeeds(
                command + f""" | jq -er 'select(.membershipInfo.rings | length >= 4 and all(.memberCount == {size})) | .clusterId'""",
                timeout=timedelta(seconds=90),
            ).strip()

        def task_rpc(method, deadline=15, **fields):
            body = json.dumps({"namespace": namespace, "identity": "dispatch", **fields})
            return inside(
                f"${rpc} -plaintext -max-time {deadline} -d {shlex.quote(body)} {endpoint} temporal.api.workflowservice.v1.WorkflowService/{method}",
                "dispatch",
            )

        with subtest("two identical servers initialize both PostgreSQL stores and form one cluster"):
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.wait_for_unit("dispatch.service")
            for member in members.values():
                member.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/temporal/status.json", timeout=timedelta(seconds=180))
            original = cluster(2)
            attributes = temporal("operator search-attribute list")
            alpha.wait_until_succeeds(attributes + """ | jq -e '.customAttributes.OrderId == "INDEXED_VALUE_TYPE_KEYWORD"'""", timeout=timedelta(seconds=60))
            describe = temporal("operator namespace describe")
            details = json.loads(alpha.succeed(describe))
            assert details["config"]["workflowExecutionRetentionTtl"] == "259200s"
            assert details["namespaceInfo"]["description"] == "fulfillment"
            assert details["namespaceInfo"]["limits"]["blobSizeLimitError"] != "3145728"
            alpha.wait_until_succeeds(inside("curl -fsS http://127.0.0.1:8000/metrics", "temporal") + " | grep '^persistence_requests{' >/dev/null", timeout=timedelta(seconds=30))

        with subtest("start a workflow on beta and find it by the declared search attribute"):
            device = json.loads(beta.succeed("ip -n idr-mesh-temporal -j -6 addr show dev idr-mesh scope global"))[0]
            address = next(a["local"] for a in device["addr_info"] if a["prefixlen"] == 128)
            started = json.loads(alpha.wait_until_succeeds(temporal(
                """workflow start -w ship-17 -t shipping --type Shipment --task-timeout 1m --search-attribute 'OrderId="A-17"'""",
                f"[{address}]:${toString client.port}",
            ), timeout=timedelta(seconds=45)))
            run = started["runId"]
            search = temporal("""workflow list --query 'OrderId="A-17"'""")
            alpha.wait_until_succeeds(search + f""" | jq -e '.[0].execution.runId == "{run}"'""", timeout=timedelta(seconds=30))

        with subtest("after beta crashes a worker receives the original execution and completes it"):
            beta.crash()
            assert cluster(1) == original
            alpha.wait_until_succeeds(temporal("workflow signal -w ship-17 --name accepted"), timeout=timedelta(seconds=60))
            # Matching spreads concurrent pollers across its four default partitions.
            poll = task_rpc("PollWorkflowTaskQueue", deadline=6, taskQueue={"name": "shipping"})
            receive = "{ " + (poll + " 2>/dev/null & ") * 4 + "wait; } | jq -e 'select(.taskToken)'"
            task = json.loads(alpha.wait_until_succeeds(receive, timeout=timedelta(seconds=60)))
            assert task["workflowExecution"]["runId"] == run
            assert any(e.get("workflowExecutionSignaledEventAttributes", {}).get("signalName") == "accepted"
                       for e in task["history"]["events"])
            alpha.succeed(task_rpc("RespondWorkflowTaskCompleted", taskToken=task["taskToken"], commands=[{
                "commandType": "COMMAND_TYPE_COMPLETE_WORKFLOW_EXECUTION",
                "completeWorkflowExecutionCommandAttributes": {},
            }]))

        with subtest("the surviving server repairs drift and picks up a deployment without restarting"):
            changed = json.loads(alpha.succeed(temporal("operator namespace update --description manual")))
            assert changed["namespaceInfo"]["description"] == "manual"
            alpha.wait_until_succeeds(describe + """ | jq -e '.namespaceInfo.description == "fulfillment"'""", timeout=timedelta(seconds=45))
            invocation = "systemctl show temporal.service -P InvocationID"
            before = alpha.succeed(invocation).strip()
            alpha.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=timedelta(seconds=90))
            alpha.wait_until_succeeds(describe + """ | jq -e '.config.workflowExecutionRetentionTtl == "345600s" and .namespaceInfo.limits.blobSizeLimitError == "3145728"'""", timeout=timedelta(seconds=60))
            assert before and alpha.succeed(invocation).strip() == before

        with subtest("the returning server joins the cluster with the completed run intact"):
            beta.start()
            beta.wait_for_unit("temporal.service", timeout=timedelta(seconds=120))
            assert cluster(2) == original
            alpha.wait_until_succeeds(search + f""" | jq -e '.[0] | .execution.runId == "{run}" and .status == "WORKFLOW_EXECUTION_STATUS_COMPLETED"'""", timeout=timedelta(seconds=45))
            assert json.loads(alpha.succeed(describe))["config"]["workflowExecutionRetentionTtl"] == "345600s"
      '';
    });
  };
}
