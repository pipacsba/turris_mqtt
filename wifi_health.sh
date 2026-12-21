#!/bin/sh

# OpenWrt wireless health monitor
# Radio: phy0
# AP:    phy0-ap1

RADIO="phy0"
AP="phy0-ap1"
STATE="/tmp/wifi-health-${RADIO}-${AP}.state"

# Collect radio survey statistics
SURVEY=$(iw dev "$AP" survey dump 2>/dev/null)

SURVEY_VALUES=$(printf '%s\n' "$SURVEY" | awk '
    /frequency:/ && /\[in use\]/ { found=1; next }
    found && /Survey data from/ { exit }
    found && /noise:/ {
        sub(/^.*:[ \t]*/, "")
        noise=$1
    }
    found && /channel active time:/ {
        sub(/^.*:[ \t]*/, "")
        active=$1
    }
    found && /channel busy time:/ {
        sub(/^.*:[ \t]*/, "")
        busy=$1
    }
    found && /channel receive time:/ {
        sub(/^.*:[ \t]*/, "")
        rx=$1
    }
    found && /channel transmit time:/ {
        sub(/^.*:[ \t]*/, "")
        tx=$1
    }
    END {
        print active+0, busy+0, rx+0, tx+0, noise
    }
')

read ACTIVE BUSY RADIO_RX RADIO_TX RADIO_NOISE <<EOF
$SURVEY_VALUES
EOF

# Collect associated client statistics
CLIENTS=$(ubus call iwinfo assoclist "{\"device\":\"$AP\"}")

getval() {
    jsonfilter -s "$CLIENTS" -e "$1" 2>/dev/null | head -n 1
}

MAC=$(getval '@.results[0].mac')
SIGNAL=$(getval '@.results[0].signal')
SIGNAL_AVG=$(getval '@.results[0].signal_avg')
NOISE=$(getval '@.results[0].noise')
RETRIES=$(getval '@.results[0].tx.retries')
FAILED=$(getval '@.results[0].tx.failed')
PACKETS=$(getval '@.results[0].tx.packets')
DROPS=$(getval '@.results[0].rx.drop_misc')
RX_RATE=$(getval '@.results[0].rx.rate')
TX_RATE=$(getval '@.results[0].tx.rate')

CLIENT_COUNT=$(printf '%s\n' "$CLIENTS" |
    jsonfilter -e '@.results[*].mac' 2>/dev/null | wc -l | tr -d ' ')

# Defaults for absent client
: "${RETRIES:=0}"
: "${FAILED:=0}"
: "${PACKETS:=0}"
: "${DROPS:=0}"
: "${RX_RATE:=0}"
: "${TX_RATE:=0}"

NOW=$(date +%s)

# Calculate differences from previous sample
VALID=0

if [ -f "$STATE" ]; then
    read OLD_TIME OLD_ACTIVE OLD_BUSY OLD_RX OLD_TX \
         OLD_MAC OLD_RETRIES OLD_FAILED OLD_PACKETS OLD_DROPS < "$STATE"

    if [ "$ACTIVE" -ge "$OLD_ACTIVE" ] 2>/dev/null; then
        D_ACTIVE=$((ACTIVE - OLD_ACTIVE))
        D_BUSY=$((BUSY - OLD_BUSY))
        D_RADIO_RX=$((RADIO_RX - OLD_RX))
        D_RADIO_TX=$((RADIO_TX - OLD_TX))
        INTERVAL=$((NOW - OLD_TIME))

        if [ "$INTERVAL" -gt 0 ] && [ "$D_ACTIVE" -gt 0 ]; then
            VALID=1
        fi
    fi

    if [ "$VALID" -eq 1 ] && [ -n "$MAC" ] &&
       [ "$MAC" = "$OLD_MAC" ] &&
       [ "$RETRIES" -ge "$OLD_RETRIES" ] 2>/dev/null &&
       [ "$FAILED" -ge "$OLD_FAILED" ] 2>/dev/null &&
       [ "$PACKETS" -ge "$OLD_PACKETS" ] 2>/dev/null &&
       [ "$DROPS" -ge "$OLD_DROPS" ] 2>/dev/null; then

        D_RETRIES=$((RETRIES - OLD_RETRIES))
        D_FAILED=$((FAILED - OLD_FAILED))
        D_PACKETS=$((PACKETS - OLD_PACKETS))
        D_DROPS=$((DROPS - OLD_DROPS))
        CLIENT_VALID=1
    else
        CLIENT_VALID=0
    fi
else
    CLIENT_VALID=0
fi

# Calculate percentages
percentage() {
    awk -v n="$1" -v d="$2" \
        'BEGIN { if (d > 0) printf "%.2f", n/d*100; else print "null" }'
}

if [ "$VALID" -eq 1 ]; then
    BUSY_PCT=$(percentage "$D_BUSY" "$D_ACTIVE")
    RADIO_RX_PCT=$(percentage "$D_RADIO_RX" "$D_ACTIVE")
    RADIO_TX_PCT=$(percentage "$D_RADIO_TX" "$D_ACTIVE")
else
    BUSY_PCT=null
    RADIO_RX_PCT=null
    RADIO_TX_PCT=null
    INTERVAL=0
fi

if [ "$CLIENT_VALID" -eq 1 ]; then
    # Successful + ultimately failed packets
    OUTCOME_DELTA=$((D_PACKETS + D_FAILED))

    # Retransmission attempts per 100 packet outcomes
    RETRIES_PER_100=$(percentage "$D_RETRIES" "$OUTCOME_DELTA")

    # Share of packet outcomes that ultimately failed
    FAILURE_PCT=$(percentage "$D_FAILED" "$OUTCOME_DELTA")

    # Keep old field names for compatibility with existing HA sensors
    RETRY_PCT=$RETRIES_PER_100
    FAILED_PCT=$FAILURE_PCT

    DROP_DELTA=$D_DROPS
    RETRY_DELTA=$D_RETRIES
    FAILED_DELTA=$D_FAILED
    PACKET_DELTA=$D_PACKETS
else
    OUTCOME_DELTA=null
    RETRIES_PER_100=null
    FAILURE_PCT=null

    RETRY_PCT=null
    FAILED_PCT=null
    DROP_DELTA=null
    RETRY_DELTA=null
    FAILED_DELTA=null
    PACKET_DELTA=null
fi

# Signal-to-noise ratio
if [ -n "$SIGNAL" ] && [ -n "$NOISE" ]; then
    SNR=$((SIGNAL - NOISE))
else
    SNR=null
fi

# Rates are reported in kbit/s
RX_MBPS=$(awk -v r="$RX_RATE" 'BEGIN {printf "%.2f", r/1000}')
TX_MBPS=$(awk -v r="$TX_RATE" 'BEGIN {printf "%.2f", r/1000}')

# Save current sample (atomic replacement)
TMP="${STATE}.$$"
printf '%s %s %s %s %s %s %s %s %s %s\n' \
    "$NOW" "$ACTIVE" "$BUSY" "$RADIO_RX" "$RADIO_TX" \
    "${MAC:-none}" "$RETRIES" "$FAILED" "$PACKETS" "$DROPS" > "$TMP"
mv "$TMP" "$STATE"

# Output JSON
printf '{
  "timestamp": %s,
  "ap": "%s",
  "client_count": %s,
  "client_mac": "%s",
  "sample_interval_s": %s,
  "radio": {
    "active_ms": %s,
    "busy_ms": %s,
    "busy_pct": %s,
    "rx_pct": %s,
    "tx_pct": %s,
    "noise_dbm": "%s"
  },
  "client": {
    "signal_dbm": "%s",
    "signal_avg_dbm": "%s",
    "noise_dbm": "%s",
    "snr_db": %s,
    "rx_rate_mbps": %s,
    "tx_rate_mbps": %s,
    "tx_packets": %s,
    "tx_retries": %s,
    "tx_failed": %s,
    "tx_packets_delta": %s,
    "tx_retries_delta": %s,
    "tx_failed_delta": %s,
    "tx_outcome_packets_delta": %s,
    "tx_retries_per_100_packets": %s,
    "tx_failure_pct": %s,
    "tx_retry_pct": %s,
    "tx_failed_pct": %s,
    "rx_drops": %s,
    "rx_drops_delta": %s
  }
}\n' \
    "$NOW" "$AP" "${CLIENT_COUNT:-0}" "${MAC:-none}" "$INTERVAL" \
    "$ACTIVE" "$BUSY" "$BUSY_PCT" "$RADIO_RX_PCT" "$RADIO_TX_PCT" \
    "${RADIO_NOISE:-unknown}" \
    "${SIGNAL:-unknown}" "${SIGNAL_AVG:-unknown}" \
    "${NOISE:-unknown}" "$SNR" \
    "$RX_MBPS" "$TX_MBPS" \
    "$PACKETS" "$RETRIES" "$FAILED" \
    "$PACKET_DELTA" "$RETRY_DELTA" "$FAILED_DELTA" \
    "$OUTCOME_DELTA" "$RETRIES_PER_100" "$FAILURE_PCT" \
    "$RETRY_PCT" "$FAILED_PCT" \
    "$DROPS" "$DROP_DELTA"
