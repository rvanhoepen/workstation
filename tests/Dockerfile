# Fresh-install stand-in for tests/container.sh: a non-root user with sudo.
# Passwordless sudo exists ONLY in this throwaway test image, so bootstrap.sh can
# run unattended; provisioning never configures it on a real machine.
ARG IMAGE=ubuntu:24.04
FROM ${IMAGE}
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends sudo git ca-certificates >/dev/null \
 && useradd -m -s /bin/bash tester \
 && usermod -aG sudo tester \
 && echo "tester ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/tester \
 && chmod 0440 /etc/sudoers.d/tester
USER tester
WORKDIR /home/tester
