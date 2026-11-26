# What every provision step reads. A step is run as `just provision <step> <dir>`
# with PROVISION_TARGET set to the target whose step list names it.
#   local  a box made from nothing in Docker on this machine, running the uat
#          build and secrets, and taken away when the run ends
#   else   a real box: fill in BOX_IP and REGISTRY once
APP=code_my_spec_preview
ARCH=arm64
case ${PROVISION_TARGET:-uat} in
  local)
    ENV_NAME=uat
    BOX_NAME=cms-box-$APP
    BOX_IP=127.0.0.1
    SSH_PORT=2222
    # By IP: kamal takes a registry named localhost for one on this machine.
    REGISTRY=127.0.0.1:5000
    HOST=code-my-spec-preview.localhost
    ;;
  *)
    ENV_NAME=${PROVISION_TARGET:-uat}
    BOX_IP=
    SSH_PORT=22
    REGISTRY=
    [ -n "$BOX_IP" ] && [ -n "$REGISTRY" ] || { echo "provision: set BOX_IP and REGISTRY in provision/env.sh"; exit 1; }
    HOST=code-my-spec-preview.$(echo "$BOX_IP" | tr . -).sslip.io
    ;;
esac
BOX=ssh://root@$BOX_IP:$SSH_PORT
IMAGE=$REGISTRY/code-my-spec-preview
REGISTRY_USER=cms_$APP
DB=app_${APP}_$ENV_NAME
ENC=envs/$ENV_NAME.enc.env
KEY=$HOME/.config/sops/age/$APP-$ENV_NAME.key
export SOPS_AGE_KEY_FILE=$KEY
