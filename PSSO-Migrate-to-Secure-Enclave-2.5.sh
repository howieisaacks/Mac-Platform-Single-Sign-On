#!/bin/zsh --no-rcs

export PATH=/usr/bin:/bin:/usr/sbin:/sbin

:<<'INFO'
----------------------------------------
TITLE: PSSO Migrate to Secure Enclave
VERSION: 2.5
PURPOSE: Migrate users from PSSO using password sync to PSSO using Secure Enclave. Prompt users to start and follow the process.

If no PSSO registration is found, the user will be prompted to register.

While the user is following steps for PSSO Secure Enclave registration, their progress is monitored.
To be considered a successful registration: 
	• The PSSO Secure Enclave profile must be installed.
	• An alternate security identity must be present
	• SSO tokens must be received and not expired
	• Login type must be Secure Enclave (POLoginTypeUserSecureEnclaveKey)

To remove the PSSO password sync profile and install the PSSO Secure Enclave profile, the Jamf Pro API is used to add the computer
to a static group scoped to receive the PSSO Secure Enclave profile and is excluded from receiving the PSSO password sync profile.
This uninstalls the PSSO password sync profile and triggers the install of the PSSO Secure Enclave profile. Normally the profile
swap is instant but the script has the smarts to wait until the profile change is complete. If the PSSO Secure Enclave profile is
not installed within 60 seconds, the script will display an alert to the user. A 3 minute timer is set for registration. An alert 
will be displayed if the 3 minute timer runs out with no successful registration.

12/14/2026 | Howie Canterbury
----------------------------------------
INFO

# GLOBAL VARIABLES
script_version="2.5"
org_name="YOUR ORG"
script_name="${ZSH_SCRIPT:t:r}"
currentUser=$(/usr/bin/stat -f '%Su' /dev/console)
currentUser_id=$(/usr/bin/id -u "$currentUser")
dialog_bin="/usr/local/bin/dialog"
comp_portal="/Applications/Company Portal.app"
user_upn=$(dscl . read /Users/"$currentUser" dsAttrTypeStandard:AltSecurityIdentities 2>/dev/null | awk -F'SSO:' '/PlatformSSO/ {print $2}')

# INTERFACE COLORS - Used in Swift Dialog - Colors below were taken from the Jamf visual style guide
# https://jamf.bynder.com/guidelines/guide/09e4aa04-da69-42b0-8fbc-76548a3fc9ed
blue_violet="#5050BC"
haiti="#100F2F"
black="#181A1C"
celtic_blue="#056AE6"
freshmaker_green="#50DEAF"
deep_sea="#00348A"
midnight_velvet="#272542"

# JAMF PRO API LOGIN
# --------------------------
# Parameter 4: API client ID
# Parameter 5: API client secret
# --------------------------
url="JAMF_PRO_URL"
client_id="API_CLIENT_ID"
client_secret="API_CLIENT_SECRET"

# JAMF API AUTHENTICATION FUNCTION
# --------------------------
jamfAPI_auth() {
	response=$(/usr/bin/curl -sS --location --request POST "${url}/api/oauth/token" \
		--header "Content-Type: application/x-www-form-urlencoded" \
		--data-urlencode "client_id=${client_id}" \
		--data-urlencode "grant_type=client_credentials" \
		--data-urlencode "client_secret=${client_secret}")
	token=$(echo "$response" | plutil -extract access_token raw -)
	token_expires_in=$(echo "$response" | plutil -extract expires_in raw -)
}

# LOG FUNCTION
# ------------------------------------------
log_file="/private/var/log/Migrate-PSSO.log"
updateLog() {
	local message="$1"
	local timestamp
	timestamp=$(/bin/date "+%Y-%m-%d %H:%M:%S")
	
	echo "${timestamp} | ${message}" | /usr/bin/tee -a "$log_file"
}

# QUIT SWIFT DIALOG
# ------------------------------------------
quit_dialog() {
	echo "quit:" >> /var/tmp/dialog.log
	sleep 2
	dialog_running=$(pgrep -x dialog)
	if [[ -n "$dialog_running" ]]; then
		echo "quit:" >> /var/tmp/dialog.log
	fi
}

# QUIT SELF SERVICE
# ------------------------------------------
quit_self_service() {
	# Exit early if Self Service isn't running
	/usr/bin/pgrep "Self Service" >/dev/null 2>&1 || return 0

	# Check if Jamf permissions profile is installed to allow running AppleScripts
	check_for_jamf_profile || {
		print "Jamf permissions profile not installed. Cannot quit Self Service via AppleScript."
		return 0
	}

	print "Attempting to quit Self Service."
	runAsUser /usr/bin/osascript -e 'tell application "Self Service" to quit' >/dev/null 2>&1 || true
	sleep 2

	if /usr/bin/pgrep "Self Service" >/dev/null 2>&1; then
		print "Self Service still running. Force quitting."
		/usr/bin/pkill "Self Service" || true
	else
		print "Self Service quit successfully."
	fi

	return 0
}

# EXIT WITH SUCCESS
# ------------------------------------------
exit_success() {
	local message="${1:-Script: ${script_name} completed successfully.}"
	updateLog "$message"
	exit 0
}

# EXIT WITH ERROR
# ------------------------------------------
exit_with_error() {
	local message="$1"
	quit_dialog
	updateLog "ERROR - ${script_name}: ${message}"
	exit 1
}

# JAMF POLICY FUNCTION
# ------------------------------------------
jamfPolicy() {
	local jamfAgent="/usr/local/jamf/bin/jamf"
	
	# To use run the function name followed by the policy custom trigger
	local policy="$1"
	"$jamfAgent" policy -event "$policy" --forceNoRecon > /dev/null 2>&1
}

# JAMF RECON FUNCTION
# ------------------------------------------
jamfRecon() {
	local jamfAgent="/usr/local/jamf/bin/jamf"
	
	"$jamfAgent" recon > /dev/null 2>&1
}

# CHECK FOR JAMF PERMISSIONS PROFILE
# ------------------------------------------
check_for_jamf_profile() {
	local jamf_permissions="XXXXXXXX" # Profile ID
	local check_installed

	check_installed=$(/usr/bin/profiles -C -v 2>/dev/null | /usr/bin/awk -F: -v id="$jamf_permissions" '
		/attribute: profileIdentifier/ {
			gsub(/^[[:space:]]+|[[:space:]]+$/, "", $NF)
			if ($NF == id) { print $NF; exit }
		}
	') || true

	[[ "$check_installed" == "$jamf_permissions" ]] && return 0
	return 1
}

# CHECK FOR SWIFT DIALOG -
# ------------------------
dialog_check() {
	local min_version="3.1"
	local dialog_version=""
	local install_policy="CUSTOM TRIGGER TO INSTALL SWIFT DIALOG"

	autoload -Uz is-at-least

	print "Checking for Swift Dialog (minimum version ${min_version})..."

	if [[ -x "$dialog_bin" ]]; then
		dialog_version=$("$dialog_bin" --version 2>/dev/null || true)
		if [[ -n "$dialog_version" ]] && is-at-least "$min_version" "$dialog_version"; then
			print "Swift Dialog ${dialog_version} installed. Continuing..."
			return 0
		fi
		print "Swift Dialog ${dialog_version:-unknown} is below ${min_version}. Installing..."
	else
		print "Swift Dialog is not installed. Installing..."
	fi

	jamfPolicy "${install_policy}" || true
	sleep 2

	# Verify install was successful
	if [[ -x "$dialog_bin" ]]; then
		dialog_version=$("$dialog_bin" --version 2>/dev/null || true)
		if [[ -n "$dialog_version" ]] && is-at-least "$min_version" "$dialog_version"; then
			print "Swift Dialog ${dialog_version} installed successfully. Continuing..."
			return 0
		fi
	fi

	print "Swift Dialog ${min_version}+ failed to install (found: ${dialog_version:-none}). Exiting..."
	exit 1
}

# CHECK LOGGED IN USER
# ------------------------------------------
check_logged_in_user() {
	if [[ "$currentUser" == "root" || "$currentUser" == "_mbsetupuser" || -z "$currentUser" ]]; then
		updateLog "No valid user is logged in. Exiting."
		exit 0
	else
		updateLog "User ${currentUser} is logged in"
	fi
}

# RUN AS USER
#-----------------------------------------
runAsUser() {
	if [[ "$currentUser" != "loginwindow" ]] && [[ -n "$currentUser" ]]; then
		/bin/launchctl asuser "$currentUser_id" sudo -u "$currentUser" -H "$@"
	fi
}

# CHECK FOR COMPANY PORTAL
#-----------------------------------------
check_comp_portal() {
	local install_policy="CUSTOM TRIGGER TO INSTALL SWIFT DIALOG"
	
	updateLog "Checking for Company Portal..."
	[[ -d "$comp_portal" ]] || { 
		updateLog "Company Portal not installed. Installing..."
		jamfPolicy "${install_policy}"
		sleep 2
	}
	
		updateLog "Company Portal is installed at ${comp_portal}. Continuing..."
		return 0
}

# CHECK FOR ALTERNATE SECURITY IDENTITY
# ------------------------------------------
alt_sec_ID() {
	local alt_sec
	alt_sec=$(/usr/bin/dscl . -read /Users/"$currentUser" dsAttrTypeStandard:AltSecurityIdentities 2>/dev/null | /usr/bin/awk -F'SSO:' '/PlatformSSO/ {print $2}') || true

	[[ -n "$alt_sec" ]] && return 0
	return 1
}

# INSTALL PLATFORM SINGLE SIGN-ON SECURE ENCLAVE PROFILE
# Add computer to Platform Single Sign-on Secure Enclave static group
# ---------------------------
install_psso_se_profile() {
	local timeout=60
	local start_time
	local group_ID
	local serial
	local jss_ID
	
	# Start authenticated API session
	updateLog "Starting API session"
	jamfAPI_auth
	
	# The API command adds the computer to the PSSO Secure Enclave group which uninstalls the old profile and installs the new one.
	group_ID="XXXXX"
	serial=$(/usr/sbin/system_profiler SPHardwareDataType 2>/dev/null | /usr/bin/awk -F': ' '/Serial Number/ {print $2}')
	jss_ID=$(curl -sS -G "${url}/api/v1/computers-inventory" --data-urlencode filter=hardware.serialNumber=="${serial}" --data-urlencode "section=GENERAL" --header "Authorization: Bearer ${token}" --header "Accept: application/json" | jq -r '.results[0].id')	

	updateLog "Uninstalling Platform Single Sign-on password sync profile. Installing Platform Single Sign-on Secure Enclave profile. Assigning to group ID ${group_ID}"
	
	# Run API call to add the computer to the PSSO Secure Enclave group
	curl -sS -X PUT "${url}/JSSResource/computergroups/id/$group_ID" -H "Authorization: Bearer ${token}" -H "Content-Type: application/xml" -d "<computer_group><computer_additions><computer><id>$jss_ID</id></computer></computer_additions></computer_group>" > /dev/null
	
	# Run check for PSSO Secure Enclave profile. If the profile has not yet installed, continue checking for install success for up to 60 seconds
	start_time=$SECONDS
	while (( SECONDS - start_time < timeout )); do
		sleep 2
		check_for_profile && { updateLog "PSSO Secure Enclave profile has been installed. Continuing..."; return 0; }
	done
	
	updateLog "Timed out after ${timeout} seconds waiting for the PSSO Secure Enclave profile to install."
	display_timeout_retry_dialog "profile"
}

# CHECK FOR SSO TOKENS
#-----------------------------------------
token_status() {
	local token_received=$(runAsUser /usr/bin/app-sso platform -s | grep -A1 "Received:" | tail -n1 | tr -d ' ')
	local token_expires=$(runAsUser /usr/bin/app-sso platform -s | grep -A1 "Expiration:" | tail -n1 | awk '{print $1}' | tr -d ' ')
	
	if [[ -n "$token_received" ]] && [[ -n "$token_expires" ]]; then
		return 0
	else
		return 1
	fi
}

# CHECK PROFILE INSTALL STATUS - Using profile IDs for better accuracy
# ------------------------
check_for_profile() {
	local psso_se_id="XXXXXXXXXXXXXX" # Profile ID
	local check_installed
	
	check_installed=$(profiles -C -v 2>/dev/null | awk -F: '/attribute: profileIdentifier/{gsub(/^[[:space:]]+/, "", $NF); print $NF}' | grep -E "$psso_se_id" | head -n 1)
	
	# Confirm installed
	[[ "$check_installed" == "$psso_se_id" ]] && return 0
	
	# If not installed
	return 1
}

# CHECK PSSO LOGIN TYPE
# ------------------------
psso_login_type() {
	local loginType
	
	if alt_sec_ID; then
		loginType=$(runAsUser /usr/bin/app-sso platform -s | /usr/bin/grep '"loginType"' | /usr/bin/sed -E 's/.*"(POLoginType[^ ]+).*/\1/' | /usr/bin/sort -u)
		
		case "$loginType" in
			POLoginTypeUserSecureEnclaveKey)
				echo "Secure Enclave"
			;;
			POLoginTypePassword)
				echo "Password Sync"
			;;
			*)
				echo "User not registered"
			;;
		esac
	else
		echo "User not registered"
	fi
}

# TRIGGER PSSO REGISTRATION PROMPT - Not currently used
# ------------------------------------------
trigger_prompt() {
	echo "Triggering PSSO registration prompt"
	pkill AppSSOAgent
	sleep 1
	runAsUser app-sso -l > /dev/null 2>&1
}

# CHECK FOR SUCCESSFUL PSSO SECURE ENCLAVE REGISTRATION
# ------------------------
check_psso_success() {
if check_for_profile && [[ "$(psso_login_type)" == "Secure Enclave" ]] && token_status; then
	return 0
else
	return 1
fi
}

# WAIT FOR PSSO SE REGISTRATION TO COMPLETE
# Write success status and quit Dialog when complete
# ------------------------
waiting_for_psso_se() {
	local timeout="180"
	local start_time=$SECONDS

	updateLog "Waiting for PSSO Secure Enclave registration to complete. Timeout: ${timeout} seconds."
	while (( SECONDS - start_time < timeout )); do
			sleep 2
		if check_psso_success; then
			updateLog "Platform Single Sign-on registration using Secure Enclave has completed."
			sleep 2
			# Authorize Company Portal to auto-fill passkeys
			passkey_auth
			# Run Jamf inventory; ensures that PSSO status shows in inventory
			updateLog "Running inventory to update PSSO status for this Mac."
			jamfRecon
			exit 0
		fi
	done

	updateLog "Timed out after ${timeout} seconds waiting for PSSO Secure Enclave registration to complete."
	display_timeout_retry_dialog "registration"
}

# RUN PSSO PROMPTS
# ------------------------
run_psso_prompts() {
	# Prompt user to migrate to PSSO Secure Enclave
	display_update_prompt

	updateLog "DEBUG - display_update_prompt returned exit code: ${update_result}"

	sleep 1
	quit_self_service

	# Process input from update prompt
	case "$update_result" in
		0)
			updateLog "User clicked the Upgrade button."
			
			# Check if PSSO Secure Enclave profile is installed; trigger install if not
			check_for_profile || { updateLog "Installing Platform Single Sign-on Secure Enclave profile"; install_psso_se_profile;  }

			# Display notification informing user that they need to check for a registration prompt
			display_notification
			;;

		*)
			updateLog "Update prompt returned unexpected exit code ${update_result}. Terminating migration."
			exit 1
			;;
	esac

	# Process input from display notification prompt
	case "$notification_result" in
		0)
			# Not currently in use. Notification has a 20-second hidden timer.
			updateLog "User clicked Continue."
			return 0
			;;
		4)
			updateLog "Dismissing look for notification alert. Timer has run out"
			return 0
			;;
		*)
			updateLog "Registration notification returned unexpected exit code ${notification_result}."
			return 1
			;;
	esac
}

# AUTHORIZE COMPANY PORTAL TO AUTOFILL PASSKEYS
# ------------------------
passkey_auth() {
	local auth_policy="CUSTOM TRIGGER FOR PASSKEY AUTH "
	
	updateLog "Authorizing Company Portal to auto-fill passkeys"
	jamfPolicy "${auth_policy}"
	
	sleep 2
	
	passkey_auth_status && { updateLog "Company Portal has been authorized to autofill passkeys"; return 0; }
	
	# If passkey auth failed
	updateLog "Failed to authorize Company Portal to autofill passkeys."
	return 1
}

# CHECK FOR SUCCESSFULL PASSKEY AUTOFILL AUTH
# ------------------------------------------
passkey_auth_status() {
        local cp_ssoext
        local cp_autofill
        
	cp_ssoext=$(runAsUser pluginkit -m | grep "com.microsoft.CompanyPortalMac.Mac-Autofill-Extension" | awk '{print $1}')
	cp_autofill=$(runAsUser pluginkit -m | grep "com.microsoft.CompanyPortalMac.ssoextension" | awk '{print $1}')
	
	if [[ "$cp_ssoext" == "+" ]] && [[ "$cp_autofill" == "+" ]]; then
		return 0
	else
		return 1
	fi
}

# DISPLAY DIALOG TO PROMPT FOR MIGRATION TO SECURE ENCLAVE
# ------------------------
display_update_prompt()  {
	local dialog_cmd
	
	dialog_cmd=(
		--moveable
		--ontop
		--bannertitle "Mac + ${org_name} Account Upgrade"
		--bannerheight "50"
		--titlefont "color=white,size=24,weight=light,shadow=1"		
		--bannerimage "color=${deep_sea},nogradient"
		--icon "SF=macbook.gen2,palette=${deep_sea},none,${celtic_blue}"
		--overlayicon "SF=lock.shield.fill,palette=${freshmaker_green},none,${midnight_velvet},bgcolor=none"
		--iconsize "200"
		--message "Click **Upgrade Account** to upgrade your ${org_name} account on this Mac to use **Secure Enclave** authentication.<br><br>**You will be prompted to register to complete the upgrade.**<br><br>:3E7CA6[After the upgrade is complete, your Mac password will no longer sync with your ${org_name} account.]<br><br>:3E7CA6[Click ? for more info.]"
		--button1text "Upgrade Account"
		--buttonsize "large"
		--button1symbol "lock.shield,color=${freshmaker_green},weight=bold"
		--buttontextsize "18"
		--background "color=white,nogradient"
		--helpsheetbuttontext "Got it!"
		--helpmessage "### We're upgrading your Mac + ${org_name} sign-in.\n This upgrade changes your Platform Single Sign-on configuration from password sync to storing your account in your Mac's Secure Enclave.<br>A secure private key will be stored on your Mac instead of your password.<br><br>Your Mac password will no longer be synchronized with your ${org_name} Entra ID password. Why is this better?<br>• No sign-in issues after changing your ${org_name} password.<br>• Your password can't be stolen since it won't be stored on your Mac.<br>• More secure access to ${org_name} services using passkeys instead of your password.<br><br>### No more password sync. Change your Mac password as often as you like. Your ${org_name} account will be unaffected.<br>"
		--appearance "light"
		--infotext "Signed in as: ${user_upn}<br>version ${script_version}"
	)
	
	runAsUser "${dialog_bin}" "${dialog_cmd[@]}"
	
	update_result="$?"
}

# DISPLAY DIALOG INSTRUCTING USER TO LOOK FOR REGISTATION NOTIFICATION
# ------------------------
display_notification()  {
	local dialog_cmd
	
	dialog_cmd=(
		--moveable
		--bannertitle "Look for Registration Required notification"
		--bannerheight "50"
		--titlefont "color=white,size=24,weight=light,shadow=1"		
		--bannerimage "color=${deep_sea},nogradient"
		--message "### Look for Registration Required prompt.<br>Click date and time to check Notification Center if the registration prompt has not appeared.<br><br>From the prompt, click **Register** to begin."
		--background "color=white,nogradient"
		--image "https://raw.githubusercontent.com/howieisaacks/Images/main/PSSOSE-Register-Prompt.png"
		--imagecaption "If screen sharing, click date and time to show notification."
		--appearance "light"
		--button1text "none" # Hides the button in Swift Dialog
		--height "450"
		--timer "20"
		--hidetimerbar
		--infotext "This window will close automatically after 20 seconds."
	)
	
	# Launch Swift Dialog; run Dialog command
	runAsUser "${dialog_bin}" "${dialog_cmd[@]}"

	notification_result="$?"
}

# DISPLAY ERROR/TIMEOUT MESSAGE
# ------------------------
display_timeout_retry_dialog() {
	local timeout_type="$1"
	local dialog_version
	local dialog_title
	local dialog_message
	local dialog_result
	local dialog_cmd
	
	case "$timeout_type" in
		profile)
			dialog_title="Account upgrade could not start"
			dialog_message="The Secure Enclave configuration did not install within 60 seconds. Click **Retry** to try again, or **Cancel** to try again later."
		;;
		registration)
			dialog_title="Account upgrade timed out"
			dialog_message="Secure Enclave registration did not complete within 3 minutes. Click **Retry** to try again, or **Cancel** to try again later."
		;;
	esac
	
	dialog_cmd=(
		--moveable
		--ontop
		--bannertitle "$dialog_title"
		--titlefont "colour=white,size=24,weight=regular,shadow=1"
		--bannerimage "colour=${deep_sea},nogradient"
		--bannerheight "50"
		--appearance "light"
		--background "color=white,nogradient"
		--message "$dialog_message"
		--icon "SF=lock.shield.fill,palette=${freshmaker_green},none,${deep_sea}"
		--overlayicon "warning"
		--centericon
		--button1text "Retry"
		--button2text "Cancel"
		--buttonsize "large"
		--buttontextsize "18" 
		--height "350"
	)
	
	# Launch Swift Dialog; run Dialog command
	runAsUser "${dialog_bin}" "${dialog_cmd[@]}"
	
	dialog_result=$?
	
	# Process response; retry or cancel
	if [[ "$dialog_result" == "0" ]]; then
		updateLog "User opted to try again"
		# Relaunch upgrade process from the beginning; skip Preflight
		main "retry"
	else
		exit_with_error "User canceled the upgrade"
	fi
}
	
# PREFLIGHT
# ------------------------
preflight() {
	updateLog "Running pre-flight checks; script version ${script_version}"
	
	# Check if a valid user is logged in; exit if no valid user is logged in
	check_logged_in_user
	
	# Check for Swift Dialog. All this useless without it!
	dialog_check
	
	# Check for Company Portal
	check_comp_portal
	
	# Check PSSO login type
		case "$(psso_login_type)" in
			"Secure Enclave")
				exit_success "PSSO login type is already Secure Enclave. Exiting..."
			;;
			"Password Sync")
				updateLog "PSSO login type is currently $(psso_login_type). Prompting user to migrate to Secure Enclave."
				return 0
			;;
			*)
				updateLog "Platform Single Sign-on is not registered. Prompting to register Platform Single Sign-on Secure Enclave"
				return 0
			;;
		esac
}

# MAIN FUNCTION
# Comment out "main" under RUN ALL FUNCTIONS to test individual functions.
# ------------------------------------------
main() {
	local no_preflight="$1"
	
	# Run preflight checks; if retrying, preflight will not run.
	[[ "$no_preflight" != "retry" ]] && preflight
	
	# Display prompt to upgrade account
	run_psso_prompts
	
	# Wait for PSSO Secure Enclave registration to complete
	waiting_for_psso_se
}

# RUN
# -----------------------------------
main "$@"



# TEST
# -----------------------------------
