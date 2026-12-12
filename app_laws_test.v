module app

import base.context as bctx
import base.errors
import observe

struct LawPrng {
mut:
	s u64
}

fn (mut r LawPrng) next() u64 {
	mut x := r.s
	x ^= x >> 12
	x ^= x << 25
	x ^= x >> 27
	r.s = x
	return x * u64(0x2545F4914F6CDD1D)
}

fn (mut r LawPrng) int_n(n int) int {
	return int(r.next() % u64(n))
}

struct IntLog {
mut:
	items []int
}

struct LawSvcState {
	idx         int
	fail_init   bool
	fail_start  bool
	log_ptr     &IntLog = unsafe { nil }
	init_marker int     = 1000
	stop_marker int     = 3000
}

fn law_init(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	st := unsafe { &LawSvcState(self) }
	if st.fail_init {
		return errors.new_literal(950001, .unavailable, 'law init fail')
	}
	mut l := st.log_ptr
	l.items << st.init_marker + st.idx
}

fn law_start(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	st := unsafe { &LawSvcState(self) }
	if st.fail_start {
		return errors.new_literal(950002, .unavailable, 'law start fail')
	}
	mut l := st.log_ptr
	l.items << 2000 + st.idx
}

fn law_stop(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	st := unsafe { &LawSvcState(self) }
	mut l := st.log_ptr
	l.items << st.stop_marker + st.idx
}

fn test_law_forward_init_start_and_reverse_stop_symmetry() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut prng := LawPrng{
		s: u64(0x9E3779B97F4A7C15)
	}
	names := ['s0', 's1', 's2', 's3', 's4', 's5', 's6', 's7']
	defer {
		unsafe { (&array(&names)).free() }
	}
	for trial := 0; trial < 30; trial++ {
		n := 1 + prng.int_n(8)
		mut a := new_app(AppConfig{
			max_services:        n
			shutdown_timeout_ms: 500
			shutdown_policy:     .best_effort_all
			clock:               clk
		})!
		mut log := &IntLog{
			items: []int{cap: n * 3}
		}
		unsafe { log.items.flags.set(.noslices) }
		mut states := []LawSvcState{cap: n}
		unsafe { states.flags.set(.noslices) }
		defer {
			a.destroy()
			unsafe {
				log.items.free()
				free(log)
				states.free()
			}
		}
		for i := 0; i < n; i++ {
			states << LawSvcState{
				idx:     i
				log_ptr: log
			}
		}
		for i := 0; i < n; i++ {
			a.register(ServiceRef{
				self:     unsafe { &states[i] }
				name:     names[i]
				init_fn:  law_init
				start_fn: law_start
				stop_fn:  law_stop
			})!
		}

		mut ctx := bctx.background()
		defer {
			ctx.destroy()
		}
		a.start(mut ctx)!
		rep := a.stop(mut ctx)!

		assert rep.started_count == n
		assert rep.stopped_count == n
		assert rep.final_state == .stopped

		// Independent oracle: [1000+0..n-1, 2000+0..n-1, 3000+n-1..0].
		assert log.items.len == n * 3
		for i := 0; i < n; i++ {
			assert log.items[i] == 1000 + i
			assert log.items[n + i] == 2000 + i
			assert log.items[2 * n + i] == 3000 + (n - 1 - i)
		}
	}
}

fn test_law_partial_init_and_start_rollback_completeness() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut prng := LawPrng{
		s: u64(0xD1B54A32D192ED03)
	}
	names := ['s0', 's1', 's2', 's3', 's4', 's5', 's6', 's7']
	defer {
		unsafe { (&array(&names)).free() }
	}
	for trial := 0; trial < 40; trial++ {
		n := 1 + prng.int_n(8)
		fail_idx := prng.int_n(n)
		fail_in_start := (trial % 2) == 1

		mut a := new_app(AppConfig{
			max_services:        n
			shutdown_timeout_ms: 500
			shutdown_policy:     .best_effort_all
			clock:               clk
		})!
		mut log := &IntLog{
			items: []int{cap: n * 3}
		}
		unsafe { log.items.flags.set(.noslices) }
		mut states := []LawSvcState{cap: n}
		unsafe { states.flags.set(.noslices) }
		defer {
			a.destroy()
			unsafe {
				log.items.free()
				free(log)
				states.free()
			}
		}
		for i := 0; i < n; i++ {
			states << LawSvcState{
				idx:        i
				fail_init:  !fail_in_start && i == fail_idx
				fail_start: fail_in_start && i == fail_idx
				log_ptr:    log
			}
		}
		for i := 0; i < n; i++ {
			a.register(ServiceRef{
				self:     unsafe { &states[i] }
				name:     names[i]
				init_fn:  law_init
				start_fn: law_start
				stop_fn:  law_stop
			})!
		}
		mut ctx := bctx.background()
		defer {
			ctx.destroy()
		}
		if _ := a.start(mut ctx) {
			assert false
		} else {
			assert errors.code_of(err) == err_start_failed
			errors.destroy_error(err)
		}
		rep := a.last_run_report()

		if !fail_in_start {
			assert rep.rolled_back_count == fail_idx
			assert log.items.len == fail_idx * 2
			for i := 0; i < fail_idx; i++ {
				assert log.items[i] == 1000 + i
				assert log.items[fail_idx + i] == 3000 + (fail_idx - 1 - i)
			}
		} else {
			assert rep.rolled_back_count == n
			assert log.items.len == n + fail_idx + n
			for i := 0; i < n; i++ {
				assert log.items[i] == 1000 + i
			}
			for i := 0; i < fail_idx; i++ {
				assert log.items[n + i] == 2000 + i
			}
			for i := 0; i < n; i++ {
				assert log.items[n + fail_idx + i] == 3000 + (n - 1 - i)
			}
		}
	}
}
