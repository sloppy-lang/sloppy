# How many objects each of ops.slop's lines makes: the runtime's count of objects made so far, as `timed` starts (its line on stderr) and as it
# ends (its line on stdout). That count is thread-local and has no debug information, so run.sh works out where it is from the program's TLS
# segment and passes it as $count_at, an offset below the thread pointer. For ALLOCATIONS=1, on a build with -g.
set pagination off
set print thread-events off
set debuginfod enabled off
break sl_stderr_write
commands
silent
printf "from\t%lu\n", *(unsigned long *)($fs_base - $count_at)
continue
end
break sl_print
commands
silent
printf "to\t%lu\n", *(unsigned long *)($fs_base - $count_at)
continue
end
run
