case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac
check sites        fast   150 "${SITE_HEALTH_CHECK:-$PINGU_ENGINE/scripts/site-health.sh}"
if [ -f "$PINGU_DATA/scripts/customer-checks.local.sh" ]; then . "$PINGU_DATA/scripts/customer-checks.local.sh"; fi
