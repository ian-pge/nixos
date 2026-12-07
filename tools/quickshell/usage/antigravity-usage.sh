# The bar starts behind Hyprlock. Asking agy for usage before PAM unlocks
# the login keyring makes it skip the keyring for an hour, even in Zed.
# Leave the retry to UsageController, which polls again after a failed read.
locked=$(busctl --user --timeout=2s get-property org.freedesktop.secrets \
  /org/freedesktop/secrets/aliases/default org.freedesktop.Secret.Collection Locked) || exit 1
[[ $locked == 'b false' ]] || exit 1
exec agy -p /usage --output-format stream-json
