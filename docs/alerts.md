# Alerts

An alert goes to a team, and rings whoever is in it. There are two kinds:

- **Now**: something people need is down, or about to be. It rings your phone, and again every 15 minutes until someone takes it.
- **This week**: something needs fixing before it matters. It's an email.

[`alerts.tf`](../tofu/observability/grafana/alerts.tf) has every one, and each says what to do. Where it's about something in a
[namespace](namespaces.md), such as a backup, a certificate or what Flux can't apply, it goes to the namespace's team with nothing for
you to set up. An object in a namespace without a team is Platform's.

## Get yours

1. Sign in to [Grafana](https://iandrewt.grafana.net) with **Entra ID**. Your Entra groups put you in your teams, each time you sign in: when your groups change,
   sign out and in again. Someone who leaves a group still gets its alerts until they next sign in, so take them out of the team by hand too.
2. Install Grafana's app on your phone, sign in to the same stack, and let it send notifications, critical ones too.
3. In Grafana, open your profile, then **IRM** → **Notification rules**. Give **Default** a step for email, and **Important** one for
   *Mobile push important*: an alert that's *now* uses the important rules. With no rule, nothing reaches you.
4. Send yourself a test of each from the app.

## How they work with everything here down

`alloy-metrics`, in the cluster, sends Grafana Cloud only what these alerts ask about, a few hundred series of the free plan's 10,000. So they don't need the NAS,
or anything else of ours that stores metrics. With the cluster, the power or the internet gone it sends nothing, and **that silence is an alert**. What the public
sees is asked from outside, by Grafana.

Two more watch the rest: one for a source that stops answering, and one for a metric an alert needs that nobody sends any more.

## Add one

1. Add it to `alerts_on_objects`, with a query that gives 1 for what's wrong and 0 for what isn't. `team = null`, with `local.of_its_team`, sends it to the
   namespace's team.
2. Name what it reads in `needs`, so its going missing is noticed.
3. If that's new, keep it in [`alloy-metrics.alloy`](../kubernetes/teams/observability/telemetry/alloy-metrics.alloy), which drops the rest.

## Set up the stack

Once, by hand:

1. In Grafana Cloud's portal, make an access policy for the whole organisation with `accesspolicies:read`, `accesspolicies:write`, `accesspolicies:delete`,
   `stacks:read` and `stack-service-accounts:write`, and a token of it. Keep the token in the `Observability` vault, as the credential of an API Credential titled
   `Grafana Cloud API Token - Tofu`.
2. Open IRM and Synthetic Monitoring once each in Grafana, which starts them.
3. Apply `identity/entra/apps`, which makes the app people sign in by.
4. Apply `observability/grafana`, the first time in two steps, since the rest needs the token that the first makes:

   ```
   tofu -chdir=tofu/observability/grafana apply -target=grafana_cloud_stack_service_account_token.tofu
   tofu -chdir=tofu/observability/grafana apply
   ```

Everyone who signs in is an editor, since Grafana tells a viewer of nothing. The stack's owner administers it, by their grafana.com account. **Grafana keeps an
email to one way of signing in**, so Entra is refused for one that another account there has.

Its `metrics_host` is what each cluster's file lets the `telemetry` namespace reach.
