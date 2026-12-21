# control/

The monitoring stack's control panel (port 8080).

- `app.py`: Python **standard library only**, no dependencies to update.
- `static/index.html`: the single-page UI.
- `Dockerfile`: Alpine image, about 15 MB.

It is separate from Grafana on purpose: a button inside Grafana can't start
Grafana. It starts/stops services with live health progress, promotes or
demotes this node's alerting role, shows the replication backlog, changes
credentials, sets alert channels and shows service logs.
