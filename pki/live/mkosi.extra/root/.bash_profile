PATH=/usr/lib/ceremony:$PATH
echo
echo "The CA's ceremony. The clock says $(date -u '+%A %-d %B %Y, %H:%M') UTC: check it."
echo "To set it: date -u -s '2026-12-31 09:00'"
echo
mountpoint --quiet /pki && cd /pki && ls || echo "Plug in the stick labelled PKI, then: cd /pki"
