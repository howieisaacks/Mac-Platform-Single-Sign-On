#!/bin/zsh --no-rcs

export PATH=/usr/bin:/bin:/usr/sbin:/sbin
set -euo pipefail

:<<'EXTENSION_ATTRIBUTE'
----------------------------------------
TITLE: Platform Single Sign-on Status
VERSION: 1.6
PURPOSE: Checks if the user is registered with Platform Single Sign-on and reports registered username, login type, and detailed token status.

12/14/2026 | Howie Canterbury
----------------------------------------
EXTENSION_ATTRIBUTE

# USER VARIABLES
currentUser=$(/usr/bin/stat -f "%Su" /dev/console)
[[ -n "$currentUser" && "$currentUser" != "loginwindow" && "$currentUser" != "root" && "$currentUser" != "_mbsetupuser" ]] || exit 0
currentUser_id=$(/usr/bin/id -u "$currentUser")

# Check if user is registered with Platform SSO
alt_sec_id=$(/usr/bin/dscl . -read "/Users/$currentUser" dsAttrTypeStandard:AltSecurityIdentities 2>/dev/null | /usr/bin/awk -F'SSO:' '/PlatformSSO/ {print $2; exit}' || true)
[[ -n "$alt_sec_id" ]] || exit 0

# RUN AS CURRENT USER FUNCTION
# ----------------------------------
runAsUser() {
	/bin/launchctl asuser "$currentUser_id" /usr/bin/sudo -u "$currentUser" "$@"
}

# Capture app-sso output once
psso_status=""
psso_rc=0
psso_status=$(runAsUser /usr/bin/app-sso platform -s 2>&1) || psso_rc=$?

# PSSO LOGIN TYPE
# Secure Enclave, Password Sync, or Smart Card
# ----------------------------------
psso_login_type() {
	local loginType
	loginType=$(/usr/bin/awk -F'"' '/"loginType"/ { split($4, a, " "); print a[1]; exit }' <<< "$psso_status")

	case "$loginType" in
		POLoginTypeUserSecureEnclaveKey)
			echo "Secure Enclave"
			;;
		POLoginTypePassword)
			echo "Password Sync"
			;;
		POLoginTypeSmartCard)
			echo "Smart Card"
			;;
		*)
			echo "Unknown"
			;;
	esac
}

# TOKEN STATUS CHECK
# Checks whether SSO tokens are present, readable, and not expired
# ----------------------------------
token_status_check() {
	if (( psso_rc != 0 )) || [[ -z "$psso_status" ]]; then
		echo "Bad - Status Unavailable"
		return 0
	fi

	local sso_tokens_section token_received token_expires_line token_expires target_epoch now_epoch

	sso_tokens_section=$(/usr/bin/awk '/SSO Tokens:/ { found=1 } found { print }' <<< "$psso_status")
	token_received=$(/usr/bin/awk '/Received:/ { if (NF > 1) { print $2 } else if (getline > 0) { print $1 }; exit }' <<< "$sso_tokens_section")
	token_expires_line=$(/usr/bin/awk '/Expiration:/ { if (NF > 1) { sub(/^.*Expiration:[[:space:]]*/, ""); print } else if (getline > 0) { gsub(/^[[:space:]]+/, ""); print }; exit }' <<< "$sso_tokens_section")
	token_expires="${token_expires_line%% *}"

	# Tokens missing or null
	if [[ -z "$token_received" || "$token_received" == "(null)" ]]; then
		echo "Bad - Not Present"
		return 0
	fi

	# Expiration timestamp missing or null
	if [[ -z "$token_expires" || "$token_expires" == "(null)" ]]; then
		echo "Bad - Expiration Missing"
		return 0
	fi

	# Parse and compare expiration timestamp in UTC
	target_epoch=$(/bin/date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$token_expires" "+%s" 2>/dev/null || true)
	now_epoch=$(/bin/date -u "+%s")

	if [[ -n "$target_epoch" ]]; then
		if (( now_epoch >= target_epoch )); then
			echo "Bad - Expired"
		else
			echo "Good"
		fi
		return 0
	fi

	# Fallback if timestamp format changes: check app-sso's own expiration label
	if [[ "$token_expires_line" == *"(Expired)"* ]]; then
		echo "Bad - Expired"
	elif [[ "$token_expires_line" == *"(Not Expired)"* ]]; then
		echo "Good"
	else
		echo "Bad - Unreadable Expiration"
	fi
}

# REPORT PSSO STATUS
echo "<result>$(/usr/bin/printf '%s\n' \
	"Registered: Yes" \
	"Username: ${alt_sec_id}" \
	"Login Type: $(psso_login_type)" \
	"Token Status: $(token_status_check)")</result>"
