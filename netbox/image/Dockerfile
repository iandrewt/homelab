FROM ghcr.io/netbox-community/netbox:v4.7.8-5.1.2@sha256:47211a3e66519a48262ad8260457cc9b873d1d64bbf841922c5d77296c75e716

COPY requirements.txt /opt/netbox/plugins.txt
RUN uv pip install --no-cache --no-deps --require-hashes -r /opt/netbox/plugins.txt
COPY homelab_entra.py /opt/netbox/netbox/

USER netbox
