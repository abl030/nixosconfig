# Log this kernel's KASLR offset once per boot (#51).
#
# The doc1/doc2 wrong-IDT-gate panics jump to another kernel's #PF gate, so
# the offset in the taken address names the kernel it came from. Import this
# into every prom guest kernel that could be that source: the L1 hosts and
# each nested L2 microVM. The line goes to the journal (shipped to Loki), the
# console (an L2's console is its microvm@ unit on the L1, and so survives the
# guest) and the kernel ring buffer (kept in a kdump's dmesg).
# See docs/wiki/infrastructure/doc1-idt-crash-test-plan.md.
{pkgs, ...}: {
  systemd.services.kaslr-fingerprint = {
    description = "Log the kernel KASLR offset for issue 51 crash matching";
    wantedBy = ["multi-user.target"];
    path = [pkgs.gawk pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      SyslogIdentifier = "kaslr-fingerprint";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
    };
    # kptr_restrict=2 (the fleet baseline) hides addresses even from root, so
    # drop it to 1 (CAP_SYSLOG only) for the single read and restore it.
    script = ''
      saved=$(cat /proc/sys/kernel/kptr_restrict)
      trap 'echo "$saved" > /proc/sys/kernel/kptr_restrict' EXIT
      if [ "$saved" -gt 1 ]; then echo 1 > /proc/sys/kernel/kptr_restrict; fi
      stext=$(awk '$3 == "_stext" { print $1; exit }' /proc/kallsyms)
      pf=$(awk '$3 == "asm_exc_page_fault" { print $1; exit }' /proc/kallsyms)
      echo "$saved" > /proc/sys/kernel/kptr_restrict
      trap - EXIT
      if [ -z "$stext" ] || [ -z "$pf" ] || [ $((16#$stext)) -eq 0 ]; then
        echo "issue51-kaslr: kallsyms unreadable (stext='$stext')" >&2
        exit 1
      fi
      # Link-time _stext is 0xffffffff81000000 (PHYSICAL_START 16 MiB).
      offset=$(( 16#$stext - 16#ffffffff81000000 ))
      line=$(printf 'issue51-kaslr host=%s kernel=%s boot_id=%s kaslr_offset=0x%x asm_exc_page_fault=0x%s' \
        "$(cat /proc/sys/kernel/hostname)" "$(uname -r)" \
        "$(cat /proc/sys/kernel/random/boot_id)" "$offset" "$pf")
      echo "$line"
      echo "<5>$line" > /dev/kmsg
    '';
  };
}
