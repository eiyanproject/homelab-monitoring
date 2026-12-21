# oci/

Runs on a small cloud VM outside the house: the only part that still works if
both nodes, the power or the internet connection fail.

| File | Purpose |
|---|---|
| `watchdog.py` + `hm-watchdog.service` | Expects a heartbeat from the lab; alerts the phone when it stops |
| `metrics-push.py` + `hm-metrics-push.service` | Pushes the VM's own metrics back to the lab |
| `login-notify.sh` | Notification on every SSH login to the VM |
| `setup-oci.sh`, `setup-oci-host.sh`, `update-oci.sh` | Install and update the above |
| `add-dashboard-path.sh` | Publish one dashboard read-only through the VM's reverse proxy |
