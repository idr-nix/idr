# The types of agentgateway's configuration as an option's value, given the
# option's location. agentgateway names the elements of some of its lists,
# and refers to them by these names, so modules add to an element by its name:
# a role sets the key of a model that an application declares. A model's name
# is what requests ask for, which several models may answer; its `id` tells
# it.
{
  lib,
  idr-lib,
}: prefix: let
  named = [["routes"] ["tcpRoutes"] ["backends"] ["routeGroups"] ["llm" "providers"] ["llm" "virtualModels"] ["mcp" "targets"]];
  # A location below the option, which may itself be below a service's:
  # null elsewhere.
  below = loc:
    if lib.take (lib.length prefix) loc == prefix
    then lib.drop (lib.length prefix) loc
    else if loc == []
    then null
    else below (lib.tail loc);
  key = loc: let
    relative = below loc;
    # A gateway's listeners and a route group's routes.
    within = owner: field: lib.length relative == 3 && lib.head relative == owner && lib.last relative == field;
  in
    # A policy names itself by a namespace and a name.
    if relative == ["policies"]
    then [["name" "namespace"] ["name" "name"]]
    else if relative == null
    then null
    else if lib.elem relative named || within "gateways" "listeners" || within "routeGroups" "routes"
    then "name"
    else if relative == ["llm" "models"]
    then "id"
    else null;
in
  idr-lib.types.jsonMergedBy {
    inherit key;
    description = "list of JSON values, merged by name where agentgateway's configuration names its elements";
  }
