#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

TOOL="${1:?usage: tokamak scp|sftp|rsync <args>}"; shift
CFG="${DIR_RUN}/ssh_config"
need "$TOOL"

up=0
for vm in $(chamber_vms); do
  vm_running "$vm" || continue
  ssh_bridge "$vm"
  up=$(( up + 1 ))
done
(( up )) || die "no chamber VM is running.  ./tokamak up"
ssh_config_write "$CHAMBER_VM"

case "$TOOL" in
  scp|sftp) exec "$TOOL" -F "$CFG" "$@" ;;
  # rsync splits -e itself; the quotes keep a TOKAMAK_ROOT with spaces whole
  rsync)    exec rsync -e "ssh -F '${CFG}'" "$@" ;;
  *)        die "not a transfer tool: ${TOOL}" ;;
esac
