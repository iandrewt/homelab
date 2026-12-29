# A service's short name, `<name>.int`: Network's record for it is a CNAME to the same name in its team's
# zone, and which team's says whose it is
data "restful_resource" "short_names" {
  provider = restful.netbox

  id = "/api/plugins/netbox-dns/records/"
  query = {
    zone   = ["int.titmuss.zone"]
    type   = ["CNAME"]
    status = ["active"]
    fields = ["name,value"]
    limit  = ["1000"]
  }

  lifecycle {
    postcondition {
      condition     = self.output.next == null
      error_message = "NetBox has more short names than one page holds, so some would be missed."
    }
    # Any other target could come to belong to someone else
    postcondition {
      condition = alltrue([
        for r in self.output.results : anytrue([
          for team in keys(module.tenancy.teams) : r.value == "${r.name}.${team}.int.titmuss.zone."
        ])
      ])
      error_message = "A name in int.titmuss.zone has to be a CNAME to the same name in a team's zone, <name>.<team>.int.titmuss.zone."
    }
  }
}

locals {
  # By name, the team whose it is
  short_names = {
    for r in data.restful_resource.short_names.output.results :
    "${r.name}.int.titmuss.zone" => split(".", trimprefix(r.value, "${r.name}."))[0]
    if !startswith(r.name, "_")
  }
}
