from social_core.backends.open_id_connect import OpenIdConnectAuth
from users.models import Group


class EntraAuth(OpenIdConnectAuth):
    name = "entra"
    DEFAULT_USE_PKCE = True
    # A public client has no secret to send in a header
    TOKEN_ENDPOINT_AUTH_METHOD = "client_secret_post"

    def user_data(self, access_token, *args, **kwargs):
        # Graph would only say again what the token does
        return self.id_token


def groups(backend, user, *args, **kwargs):
    """Set at every sign-in: SOCIAL_AUTH_ENTRA_GROUPS names NetBox's group for each of Entra's, by object ID."""
    names = backend.setting("GROUPS")
    held = backend.id_token.get("groups", [])
    user.groups.set(Group.objects.filter(name__in=[names[id] for id in held if id in names]))
