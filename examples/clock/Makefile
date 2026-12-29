# Run flint build --lib --header first.
.PHONY: run
run: build/host
	@./build/host

build/host: host.c clock_sqlite.h build/clock.h build/libclock.a
	@$(CC) $(CPPFLAGS) $(CFLAGS) -Ibuild host.c build/libclock.a $(LDFLAGS) -pthread -lsqlite3 $(LDLIBS) -o $@
