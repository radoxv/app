// Pure deterministic motion mathematics for app.ui: closed-form damped harmonic
// springs, safeguarded Newton+bisection cubic-bezier evaluation, and explicit
// asymptotic rubber-band overscroll resistance. Zero allocations; fail-closed on NaN/Inf.
module ui

import base.errors
import math

pub const min_spring_response_ms = f64(10.0)
pub const max_spring_response_ms = f64(10_000.0)
pub const min_spring_bounce = f64(-1.0)
pub const max_spring_bounce = f64(0.8)
pub const spring_crit_eps = f64(1e-6)

// SpringParams parameterizes a damped spring by perceptual response period (ms)
// and bounce in [-1.0, 0.8] (0.0 = critically damped, >0 = underdamped, <0 = overdamped).
// Zero value fails closed on validate().
pub struct SpringParams {
pub:
	response_ms f64
	bounce      f64
}

pub const preset_spring_snappy = SpringParams{
	response_ms: 180.0
	bounce:      0.0
}

pub const preset_spring_bouncy = SpringParams{
	response_ms: 260.0
	bounce:      0.35
}

pub const preset_spring_smooth = SpringParams{
	response_ms: 280.0
	bounce:      0.0
}

pub const preset_spring_gentle = SpringParams{
	response_ms: 380.0
	bounce:      0.0
}

// SpringDynamics holds angular frequency omega0 (rad/s) and damping ratio zeta.
pub struct SpringDynamics {
pub:
	omega0 f64
	zeta   f64
}

// SpringSample holds closed-form spring displacement x(dt) and velocity v(dt).
pub struct SpringSample {
pub:
	position f64
	velocity f64
}

fn is_finite_f64(v f64) bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

// validate enforces finite response_ms in [10, 10000] and bounce in [-1.0, 0.8].
// Rejects zero-value SpringParams{} with err_invalid_config.
pub fn (p SpringParams) validate() ! {
	if !is_finite_f64(p.response_ms) || !is_finite_f64(p.bounce) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'spring parameters must be finite')
	}
	if p.response_ms < min_spring_response_ms || p.response_ms > max_spring_response_ms {
		return errors.new_literal(err_invalid_config, .invalid_input, 'spring response_ms out of range')
	}
	if p.bounce < min_spring_bounce || p.bounce > max_spring_bounce {
		return errors.new_literal(err_invalid_config, .invalid_input, 'spring bounce out of range')
	}
}

// dynamics converts validated SpringParams into (omega0, zeta).
// When allow_overshoot is false, zeta is clamped >= 1.0 to forbid overshoot.
pub fn (p SpringParams) dynamics(allow_overshoot bool) !SpringDynamics {
	p.validate()!
	period_s := p.response_ms / 1000.0
	omega0 := (2.0 * math.pi) / period_s
	mut zeta := if p.bounce >= 0.0 {
		1.0 - p.bounce
	} else {
		denom := 1.0 + p.bounce
		if denom <= 0.25 {
			4.0
		} else {
			1.0 / denom
		}
	}
	if !allow_overshoot && zeta < 1.0 {
		zeta = 1.0
	}
	return SpringDynamics{
		omega0: omega0
		zeta:   zeta
	}
}

// Conservative log-domain safety ceiling: fail closed within 1e-11 relative of max_f64
// (ln(max_f64) ~= 709.78271289338397) where log/exp assembly rounding (~1e-13) cannot exclude overflow.
const log_safe_max_f64 = f64(709.78271289338397 - 1.0e-11)
const log_min_subnormal_f64 = f64(-746.0)
const min_normal_f64 = f64(2.2250738585072014e-308)
const max_reliable_phase_rad = f64(1073741824.0) // 2^30 rad (ulp <= 1.2e-7 rad)
const overdamped_modal_ln_delta = f64(-0.6931471805599453) // ln(0.5)

struct LogTerm {
	sign i8
	ln   f64
}

fn exp_clamped(lv f64) f64 {
	if math.is_nan(lv) {
		return lv
	}
	if lv < log_min_subnormal_f64 {
		return 0.0
	}
	if lv > log_safe_max_f64 {
		return math.inf(1)
	}
	return math.exp(lv)
}

// Direct binary64 product/quotient helpers avoid 1-3 ULP log/exp round-trip drift
// on normal inputs while keeping log-domain scaling as an overflow/underflow fallback.
fn direct_mul2_or_exp(a f64, b f64, ln_sum f64) f64 {
	p := a * b
	if is_finite_f64(p) && p >= min_normal_f64 {
		return p
	}
	return exp_clamped(ln_sum)
}

fn direct_mul3_or_exp(a f64, b f64, c f64, ln_sum f64) f64 {
	ab := a * b
	if is_finite_f64(ab) && ab >= min_normal_f64 {
		abc := ab * c
		if is_finite_f64(abc) && abc >= min_normal_f64 {
			return abc
		}
	}
	ac := a * c
	if is_finite_f64(ac) && ac >= min_normal_f64 {
		abc := ac * b
		if is_finite_f64(abc) && abc >= min_normal_f64 {
			return abc
		}
	}
	bc := b * c
	if is_finite_f64(bc) && bc >= min_normal_f64 {
		abc := bc * a
		if is_finite_f64(abc) && abc >= min_normal_f64 {
			return abc
		}
	}
	return exp_clamped(ln_sum)
}

fn direct_div3_or_exp(num f64, d1 f64, d2 f64, ln_val f64) f64 {
	p := d1 * d2
	if is_finite_f64(p) && p >= min_normal_f64 {
		q := num / p
		if is_finite_f64(q) && q >= min_normal_f64 {
			return q
		}
	}
	q1 := num / d1
	if is_finite_f64(q1) && q1 >= min_normal_f64 {
		q2 := q1 / d2
		if is_finite_f64(q2) && q2 >= min_normal_f64 {
			return q2
		}
	}
	return exp_clamped(ln_val)
}

fn log_term_val(v f64) LogTerm {
	if v == 0.0 {
		return LogTerm{}
	}
	if v < 0.0 {
		return LogTerm{
			sign: -1
			ln:   math.log(-v)
		}
	}
	return LogTerm{
		sign: 1
		ln:   math.log(v)
	}
}

fn log_term_shift(t LogTerm, delta_ln f64) LogTerm {
	if t.sign == 0 {
		return LogTerm{}
	}
	return LogTerm{
		sign: t.sign
		ln:   t.ln + delta_ln
	}
}

fn log_term_neg(t LogTerm) LogTerm {
	if t.sign == 0 {
		return LogTerm{}
	}
	return LogTerm{
		sign: -t.sign
		ln:   t.ln
	}
}

fn log_term_mul(a LogTerm, b LogTerm, delta_ln f64) LogTerm {
	if a.sign == 0 || b.sign == 0 {
		return LogTerm{}
	}
	return LogTerm{
		sign: if a.sign == b.sign { i8(1) } else { i8(-1) }
		ln:   a.ln + b.ln + delta_ln
	}
}

fn log_term_to_f64(t LogTerm) f64 {
	if t.sign == 0 {
		return 0.0
	}
	mag := exp_clamped(t.ln)
	return if t.sign < 0 { -mag } else { mag }
}

fn add_log_terms(a LogTerm, b LogTerm) LogTerm {
	if a.sign == 0 {
		return b
	}
	if b.sign == 0 {
		return a
	}
	hi := if a.ln >= b.ln { a } else { b }
	lo := if a.ln >= b.ln { b } else { a }
	diff := lo.ln - hi.ln
	if diff < -40.0 {
		return hi
	}
	if a.sign == b.sign {
		return LogTerm{
			sign: hi.sign
			ln:   hi.ln + math.log(1.0 + math.exp(diff))
		}
	}
	if diff == 0.0 {
		return LogTerm{}
	}
	rem := -math.expm1(diff)
	if rem <= 0.0 {
		return LogTerm{}
	}
	return LogTerm{
		sign: hi.sign
		ln:   hi.ln + math.log(rem)
	}
}

fn add_3_log_terms(a LogTerm, b LogTerm, c LogTerm) LogTerm {
	mut t0 := a
	mut t1 := b
	mut t2 := c
	if t0.sign == 0 {
		return add_log_terms(t1, t2)
	}
	if t1.sign == 0 {
		return add_log_terms(t0, t2)
	}
	if t2.sign == 0 {
		return add_log_terms(t0, t1)
	}
	if t1.ln > t0.ln {
		tmp := t0
		t0 = t1
		t1 = tmp
	}
	if t2.ln > t0.ln {
		tmp := t0
		t0 = t2
		t2 = tmp
	}
	if t2.ln > t1.ln {
		tmp := t1
		t1 = t2
		t2 = tmp
	}
	return add_log_terms(add_log_terms(t0, t1), t2)
}

const ln2_f64 = f64(0.693147180559945309417232121458176568)

// norm_log_term converts mant * 2^exp into a LogTerm without forming mant * 2^exp in binary64.
fn norm_log_term(mant f64, exp int) LogTerm {
	if mant == 0.0 {
		return LogTerm{}
	}
	if mant < 0.0 {
		return LogTerm{
			sign: -1
			ln:   math.log(-mant) + f64(exp) * ln2_f64
		}
	}
	return LogTerm{
		sign: 1
		ln:   math.log(mant) + f64(exp) * ln2_f64
	}
}

fn two_sum_f64(a f64, b f64) (f64, f64) {
	s := a + b
	bb := s - a
	err := (a - (s - bb)) + (b - bb)
	return s, err
}

fn two_prod_f64(a f64, b f64) (f64, f64) {
	p := a * b
	err := math.fma(a, b, -p)
	return p, err
}

fn exp_grow_f64(mut e [16]f64, n_in int, b f64) int {
	if b == 0.0 {
		return n_in
	}
	mut q := b
	mut out_n := 0
	for i := 0; i < n_in; i++ {
		s, err := two_sum_f64(q, e[i])
		q = s
		if err != 0.0 && out_n < 16 {
			e[out_n] = err
			out_n++
		}
	}
	if q != 0.0 && out_n < 16 {
		e[out_n] = q
		out_n++
	}
	return out_n
}

fn exp_scale_f64(src [16]f64, n_src int, b f64, mut dst [16]f64) int {
	if b == 0.0 || n_src == 0 {
		return 0
	}
	mut n_dst := 0
	for i := 0; i < n_src; i++ {
		p, err := two_prod_f64(src[i], b)
		if err != 0.0 {
			n_dst = exp_grow_f64(mut dst, n_dst, err)
		}
		if p != 0.0 {
			n_dst = exp_grow_f64(mut dst, n_dst, p)
		}
	}
	return n_dst
}

fn exp_sum_to_f64(e [16]f64, n int) f64 {
	mut acc := 0.0
	for i := 0; i < n; i++ {
		acc += e[i]
	}
	return acc
}

// combine_norm_expansions adds two exact non-overlapping expansions (e1 * 2^exp1) + (e2 * 2^exp2)
// and returns the exact leading LogTerm without rounding or underflow loss.
fn combine_norm_expansions(e1 [16]f64, n1 int, exp1 int, e2 [16]f64, n2 int, exp2 int) LogTerm {
	if n1 == 0 {
		return if n2 == 0 { LogTerm{} } else { norm_log_term(exp_sum_to_f64(e2, n2), exp2) }
	}
	if n2 == 0 {
		return norm_log_term(exp_sum_to_f64(e1, n1), exp1)
	}
	_, top1 := math.frexp(e1[n1 - 1])
	_, top2 := math.frexp(e2[n2 - 1])
	eff1 := exp1 + top1
	eff2 := exp2 + top2
	if eff1 - eff2 > 180 {
		return norm_log_term(exp_sum_to_f64(e1, n1), exp1)
	}
	if eff2 - eff1 > 180 {
		return norm_log_term(exp_sum_to_f64(e2, n2), exp2)
	}
	base_exp := if eff1 >= eff2 { eff1 } else { eff2 }
	mut acc := [16]f64{}
	mut na := 0
	shift1 := exp1 - base_exp
	shift2 := exp2 - base_exp
	for i := 0; i < n1; i++ {
		acc_val := math.ldexp(e1[i], shift1)
		na = exp_grow_f64(mut acc, na, acc_val)
	}
	for i := 0; i < n2; i++ {
		acc_val := math.ldexp(e2[i], shift2)
		na = exp_grow_f64(mut acc, na, acc_val)
	}
	if na == 0 {
		return LogTerm{}
	}
	return norm_log_term(exp_sum_to_f64(acc, na), base_exp)
}

// exact_vieta_quad_q evaluates Q = (v0 + k1*x0)*(v0 + k2*x0) = v0^2 + 2*omega0*zeta*x0*v0 + omega0^2*x0^2
// exactly via exponent-normalized Shewchuk expansions (zero square root, zero asymptotic truncation).
fn exact_vieta_quad_q(x0 f64, v0 f64, omega0 f64, zeta f64, cancel_slow bool) LogTerm {
	mw, ew := math.frexp(omega0)
	mz, ez := math.frexp(zeta)
	mx, ex := math.frexp(x0)
	mv, ev := math.frexp(v0)

	// Build exact expansion of (omega0 * x0)^2 at base exponent 2*(ew + ex).
	wx_hi, wx_lo := two_prod_f64(mw, mx)
	mut t3 := [16]f64{}
	mut n3 := 0
	p_hh, e_hh := two_prod_f64(wx_hi, wx_hi)
	n3 = exp_grow_f64(mut t3, n3, e_hh)
	n3 = exp_grow_f64(mut t3, n3, p_hh)
	p_hl, e_hl := two_prod_f64(wx_hi, wx_lo)
	n3 = exp_grow_f64(mut t3, n3, 2.0 * e_hl)
	n3 = exp_grow_f64(mut t3, n3, 2.0 * p_hl)
	p_ll, e_ll := two_prod_f64(wx_lo, wx_lo)
	n3 = exp_grow_f64(mut t3, n3, e_ll)
	n3 = exp_grow_f64(mut t3, n3, p_ll)
	e3 := 2 * (ew + ex)

	if cancel_slow {
		// Factor Q = v0 * (v0 + 2*omega0*zeta*x0) + (omega0*x0)^2.
		e_mid := 1 + ew + ez + ex
		mut p_exp := [16]f64{}
		mut np := 0
		wz_hi, wz_lo := two_prod_f64(mw, mz)
		a_hi, a_lo := two_prod_f64(wz_hi, mx)
		np = exp_grow_f64(mut p_exp, np, a_lo)
		np = exp_grow_f64(mut p_exp, np, a_hi)
		b_hi, b_lo := two_prod_f64(wz_lo, mx)
		np = exp_grow_f64(mut p_exp, np, b_lo)
		np = exp_grow_f64(mut p_exp, np, b_hi)
		np = exp_grow_f64(mut p_exp, np, math.ldexp(mv, ev - e_mid))
		mut t12 := [16]f64{}
		n12 := exp_scale_f64(p_exp, np, mv, mut t12)
		return combine_norm_expansions(t12, n12, ev + e_mid, t3, n3, e3)
	}

	// cancel_fast: factor Q = (omega0*x0) * (omega0*x0 + 2*zeta*v0) + v0^2.
	e_wx := ew + ex
	e_zv := 1 + ez + ev
	mut r_exp := [16]f64{}
	mut nr := 0
	nr = exp_grow_f64(mut r_exp, nr, wx_lo)
	nr = exp_grow_f64(mut r_exp, nr, wx_hi)
	zv_hi, zv_lo := two_prod_f64(mz, mv)
	nr = exp_grow_f64(mut r_exp, nr, math.ldexp(zv_lo, e_zv - e_wx))
	nr = exp_grow_f64(mut r_exp, nr, math.ldexp(zv_hi, e_zv - e_wx))
	mut t23_a := [16]f64{}
	n23_a := exp_scale_f64(r_exp, nr, wx_hi, mut t23_a)
	mut t23_b := [16]f64{}
	n23_b := exp_scale_f64(r_exp, nr, wx_lo, mut t23_b)
	mut t23 := t23_a
	mut n23 := n23_a
	for i := 0; i < n23_b; i++ {
		n23 = exp_grow_f64(mut t23, n23, t23_b[i])
	}
	mut t1 := [16]f64{}
	mut n1 := 0
	vv_hi, vv_lo := two_prod_f64(mv, mv)
	n1 = exp_grow_f64(mut t1, n1, vv_lo)
	n1 = exp_grow_f64(mut t1, n1, vv_hi)
	return combine_norm_expansions(t23, n23, 2 * e_wx, t1, n1, 2 * ev)
}

// modal_num_norm computes a + (mw*2^ew) * (gh_m*2^gh_e + gl_m*2^gl_e) * x with exponent-normalized
// 106-bit FMA arithmetic, eliminating subnormal underflow, premature overflow, and 1-ULP root errors
// across the full IEEE-754 binary64 exponent range.
fn modal_num_norm(a f64, mw f64, ew int, gh_m f64, gh_e int, gl_m f64, gl_e int, x f64) LogTerm {
	if x == 0.0 {
		return log_term_val(a)
	}
	mx, ex := math.frexp(x)
	ea := ew + gh_e + ex
	u_hi := mw * gh_m
	u_lo := math.fma(mw, gh_m, -u_hi)
	p_hi := u_hi * mx
	p_lo := math.fma(u_hi, mx, -p_hi) + u_lo * mx

	eb := ew + gl_e + ex
	b_mant := if gl_m == 0.0 { 0.0 } else { (mw * gl_m) * mx }
	b_term := if b_mant == 0.0 { LogTerm{} } else { norm_log_term(b_mant, eb) }

	if a == 0.0 {
		if b_mant != 0.0 && (eb - ea) >= -200 && (eb - ea) <= 200 {
			return norm_log_term(p_hi + (p_lo + math.ldexp(b_mant, eb - ea)), ea)
		}
		return add_log_terms(norm_log_term(p_hi + p_lo, ea), b_term)
	}
	ma, e_a := math.frexp(a)
	diff_e := e_a - ea
	if diff_e > 60 {
		return add_log_terms(norm_log_term(ma, e_a), add_log_terms(norm_log_term(p_hi + p_lo,
			ea), b_term))
	}
	if diff_e < -60 {
		return add_log_terms(norm_log_term(p_hi + p_lo, ea), add_log_terms(norm_log_term(ma,
			e_a), b_term))
	}
	a_s := math.ldexp(ma, diff_e)
	s := a_s + p_hi
	bb := s - a_s
	err_s := (a_s - (s - bb)) + (p_hi - bb)
	if b_mant != 0.0 && (eb - ea) >= -200 && (eb - ea) <= 200 {
		b_s := math.ldexp(b_mant, eb - ea)
		rem := s + (err_s + (p_lo + b_s))
		return norm_log_term(rem, ea)
	}
	rem := s + (err_s + p_lo)
	return add_log_terms(norm_log_term(rem, ea), b_term)
}

// eval_spring_closed_form evaluates exact analytical spring displacement x(dt_s)
// and velocity v(dt_s) from initial anchor (x0, v0) with angular frequency omega0 > 0,
// damping ratio zeta >= 0, and elapsed seconds dt_s >= 0. Zero time-step integration drift.
pub fn eval_spring_closed_form(x0 f64, v0 f64, omega0 f64, zeta f64, dt_s f64) !SpringSample {
	if !is_finite_f64(x0) || !is_finite_f64(v0) || !is_finite_f64(omega0)
		|| !is_finite_f64(zeta) || !is_finite_f64(dt_s) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation inputs must be finite')
	}
	if omega0 <= 0.0 || zeta < 0.0 || dt_s < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'spring requires omega0 > 0, zeta >= 0, dt_s >= 0')
	}
	if dt_s == 0.0 {
		return SpringSample{
			position: x0
			velocity: v0
		}
	}
	ln_w := math.log(omega0)
	ln_t := math.log(dt_s)

	if zeta == 1.0 {
		// Exact critically damped (expanded velocity eliminates b - omega0*(x0 + b*t) cancellation):
		//   x(t) = e^(-a) * (x0 + x0*a + v0*t),  a = omega0*t
		//   v(t) = e^(-a) * (v0*(1 - a) - omega0^2*x0*t)
		ln_a := ln_w + ln_t
		arg := direct_mul2_or_exp(omega0, dt_s, ln_a)
		if math.is_inf(arg, 0) {
			return SpringSample{
				position: 0.0
				velocity: 0.0
			}
		}
		tx0 := log_term_val(x0)
		tv0 := log_term_val(v0)
		x_t1 := log_term_shift(tx0, -arg)
		x_t2 := log_term_shift(tx0, ln_a - arg)
		x_t3 := log_term_shift(tv0, ln_t - arg)
		x := log_term_to_f64(add_3_log_terms(x_t1, x_t2, x_t3))

		v_t1 := if arg <= 1.0e15 {
			one_minus_arg := if arg <= 2.0 && is_finite_f64(omega0 * dt_s) {
				math.fma(-omega0, dt_s, 1.0)
			} else {
				1.0 - arg
			}
			log_term_mul(tv0, log_term_val(one_minus_arg), -arg)
		} else {
			log_term_shift(log_term_neg(tv0), ln_a - arg)
		}
		v_t2 := log_term_shift(log_term_neg(tx0), 2.0 * ln_w + ln_t - arg)
		v := log_term_to_f64(add_log_terms(v_t1, v_t2))
		if !is_finite_f64(x) || !is_finite_f64(v) {
			return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation overflowed finite range')
		}
		return SpringSample{
			position: x
			velocity: v
		}
	}

	if zeta < 1.0 {
		// Exact underdamped sinc formulation (continuous all the way to zeta = 1 - ulp, zero division by beta/wd):
		//   x(t) = e^(-a) * (x0*cos(phi) + (v0 + zeta*omega0*x0)*t*sinc(phi))
		//   v(t) = e^(-a) * (v0*cos(phi) - (omega0^2*x0 + zeta*omega0*v0)*t*sinc(phi))
		beta := math.sqrt((1.0 - zeta) * (1.0 + zeta))
		ln_b := math.log(beta)
		ln_arg := if zeta == 0.0 {
			math.inf(-1)
		} else {
			math.log(zeta) + ln_w + ln_t
		}
		arg := if zeta == 0.0 { 0.0 } else { direct_mul3_or_exp(zeta, omega0, dt_s, ln_arg) }
		ln_phi := ln_w + ln_b + ln_t
		phi := direct_mul3_or_exp(omega0, beta, dt_s, ln_phi)

		if phi > max_reliable_phase_rad {
			// Check whether exponential decay guarantees exact (0, 0) regardless of phase;
			// otherwise phase mod 2*pi cannot be resolved accurately -> fail closed.
			if arg > 0.0 {
				if math.is_inf(arg, 0) {
					return SpringSample{
						position: 0.0
						velocity: 0.0
					}
				}
				ln_z := math.log(zeta)
				mut max_amp_ln := log_min_subnormal_f64 - 10.0
				if x0 != 0.0 {
					lx := math.log(math.abs(x0))
					cand_x1 := lx
					cand_x2 := lx + ln_z - ln_b
					cand_v := lx + ln_w - ln_b
					if cand_x1 > max_amp_ln {
						max_amp_ln = cand_x1
					}
					if cand_x2 > max_amp_ln {
						max_amp_ln = cand_x2
					}
					if cand_v > max_amp_ln {
						max_amp_ln = cand_v
					}
				}
				if v0 != 0.0 {
					lv := math.log(math.abs(v0))
					cand_x := lv - ln_w - ln_b
					cand_v1 := lv
					cand_v2 := lv + ln_z - ln_b
					if cand_x > max_amp_ln {
						max_amp_ln = cand_x
					}
					if cand_v1 > max_amp_ln {
						max_amp_ln = cand_v1
					}
					if cand_v2 > max_amp_ln {
						max_amp_ln = cand_v2
					}
				}
				if max_amp_ln - arg < log_min_subnormal_f64 - 2.0 {
					return SpringSample{
						position: 0.0
						velocity: 0.0
					}
				}
			}
			return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation phase exceeds reliable reduction bound')
		}

		if math.is_inf(arg, 0) {
			return SpringSample{
				position: 0.0
				velocity: 0.0
			}
		}
		mut dphi := 0.0
		mut has_exact_dphi := false
		if zeta == 0.0 {
			p := omega0 * dt_s
			if is_finite_f64(p) && p >= min_normal_f64 {
				dphi = math.fma(omega0, dt_s, -phi)
				has_exact_dphi = true
			}
		} else {
			wt := omega0 * dt_s
			if is_finite_f64(wt) && wt >= min_normal_f64 {
				dwt := math.fma(omega0, dt_s, -wt)
				p := wt * beta
				if is_finite_f64(p) && p >= min_normal_f64 {
					dphi = math.fma(wt, beta, -phi) + dwt * beta
				}
			}
		}
		c_raw := math.cos(phi)
		s_raw := math.sin(phi)
		c := c_raw - dphi * s_raw
		sinc_phi := if phi < 1.0e-8 {
			1.0 - (phi * phi) / 6.0
		} else {
			(s_raw + dphi * c_raw) / phi
		}
		tc := log_term_val(c)
		ts := log_term_val(sinc_phi)
		tx0 := log_term_val(x0)
		tv0 := log_term_val(v0)

		x_t1 := log_term_mul(tx0, tc, -arg)
		x_t2 := log_term_mul(tv0, ts, ln_t - arg)
		x_t3 := if zeta == 0.0 {
			LogTerm{}
		} else {
			log_term_mul(tx0, ts, ln_arg - arg)
		}
		x := log_term_to_f64(add_3_log_terms(x_t1, x_t2, x_t3))

		v_t1 := log_term_mul(tv0, tc, -arg)
		v_t2 := log_term_mul(log_term_neg(tx0), ts, 2.0 * ln_w + ln_t - arg)
		v_t3 := if zeta == 0.0 {
			LogTerm{}
		} else {
			log_term_mul(log_term_neg(tv0), ts, ln_arg - arg)
		}
		v := log_term_to_f64(add_3_log_terms(v_t1, v_t2, v_t3))
		if !is_finite_f64(x) || !is_finite_f64(v) {
			return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation overflowed finite range')
		}
		// Reject when remaining phase-rounding uncertainty multiplied by velocity/position envelope
		// could conceal a genuine overflow past max_f64.
		if phi >= 1.0e-8 {
			ln_phi_unc := if has_exact_dphi {
				ln_phi - 69.31471805599453 // 2^-100 * phi
			} else {
				ln_phi - 35.35050620855721 // 2^-51 * phi
			}
			if x0 != 0.0 {
				dv_unc := exp_clamped(ln_phi_unc + math.log(math.abs(x0)) + ln_w - ln_b - arg)
				if !is_finite_f64(dv_unc) || !is_finite_f64(math.abs(v) + dv_unc) {
					return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation phase uncertainty cannot exclude overflow')
				}
			}
			if v0 != 0.0 {
				dx_unc := exp_clamped(ln_phi_unc + math.log(math.abs(v0)) - ln_w - ln_b - arg)
				if !is_finite_f64(dx_unc) || !is_finite_f64(math.abs(x) + dx_unc) {
					return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation phase uncertainty cannot exclude overflow')
				}
			}
		}
		return SpringSample{
			position: x
			velocity: v
		}
	}

	// Exact overdamped (zeta > 1.0): factored sigma = sqrt(1 - 1/zeta^2) in (0, 1].
	// Uses direct modal decomposition for Delta >= 0.5 (preserving fast mode under exact
	// slow-mode cancellation v0 == -k2*x0) and expm1 formulation for Delta < 0.5
	// (preventing small-Delta / small-omega0 / near-critical cancellation).
	sigma := if zeta > 1.0e8 {
		inv_z := 1.0 / zeta
		math.sqrt(1.0 - inv_z * inv_z)
	} else {
		math.sqrt((zeta - 1.0) * (zeta + 1.0)) / zeta
	}
	one_plus_s := 1.0 + sigma
	ln_z := math.log(zeta)
	ln_s := math.log(sigma)
	ln_1ps := math.log(one_plus_s)

	ln_k1 := ln_w - ln_z - ln_1ps
	ln_k2 := ln_w + ln_z + ln_1ps
	k1 := direct_div3_or_exp(omega0, zeta, one_plus_s, ln_k1)
	k2 := direct_mul3_or_exp(zeta, one_plus_s, omega0, ln_k2)
	ln_a1 := ln_k1 + ln_t
	ln_a2 := ln_k2 + ln_t
	wt := omega0 * dt_s
	a1 := if is_finite_f64(wt) && wt >= min_normal_f64 {
		direct_div3_or_exp(wt, zeta, one_plus_s, ln_a1)
	} else {
		direct_mul2_or_exp(k1, dt_s, ln_a1)
	}
	a2 := if is_finite_f64(wt) && wt >= min_normal_f64 {
		direct_mul3_or_exp(wt, zeta, one_plus_s, ln_a2)
	} else {
		direct_mul2_or_exp(k2, dt_s, ln_a2)
	}

	ln_d := math.log(2.0) + ln_w + ln_z + ln_s
	ln_delta := ln_d + ln_t

	mut x := 0.0
	mut v := 0.0
	if ln_delta >= overdamped_modal_ln_delta {
		// Exponent-normalized 106-bit root factors g = zeta + sqrt(zeta^2 - 1) and 1/g
		// preserve full cancellation accuracy across the entire binary64 exponent range.
		mw, ew := math.frexp(omega0)
		mut gh_m := 0.0
		mut gh_e := 0
		mut gl_m := 0.0
		mut gl_e := 0
		if zeta <= 1.0e8 {
			z2 := zeta * zeta
			z2_err := math.fma(zeta, zeta, -z2)
			rad_hi := z2 - 1.0
			rad_lo := (z2 - rad_hi - 1.0) + z2_err
			s_hi := math.sqrt(rad_hi)
			s_lo := (math.fma(-s_hi, s_hi, rad_hi) + rad_lo) / (2.0 * s_hi)
			g_hi := zeta + s_hi
			bb := g_hi - zeta
			g_lo := ((zeta - (g_hi - bb)) + (s_hi - bb)) + s_lo
			gh_m, gh_e = math.frexp(g_hi)
			if g_lo != 0.0 {
				gl_m, gl_e = math.frexp(g_lo)
			}
		} else {
			mz, ez := math.frexp(zeta)
			gh_m = mz
			gh_e = ez + 1
			// Asymptotic expansion: sqrt(zeta^2 - 1) = zeta - 1/(2*zeta) - O(zeta^-3), accurate >106 bits for zeta > 1e8.
			m_gl, d_gl := math.frexp(-0.5 / mz)
			gl_m = m_gl
			gl_e = -ez + d_gl
		}
		// Normalized reciprocal 1/g = (igh_m*2^igh_e) + (igl_m*2^igl_e).
		inv_g_raw := 1.0 / gh_m
		igh_m, d_ig := math.frexp(inv_g_raw)
		igh_e := -gh_e + d_ig
		rem_inv := math.fma(-inv_g_raw, gh_m, 1.0) / gh_m
		mut igl_m := 0.0
		mut igl_e := 0
		if gl_m != 0.0 && (gl_e - gh_e) >= -200 {
			comb := rem_inv - math.ldexp(gl_m / (gh_m * gh_m), gl_e - gh_e)
			if comb != 0.0 {
				m_c, d_c := math.frexp(comb)
				igl_m = m_c
				igl_e = -gh_e + d_c
			}
		} else if rem_inv != 0.0 {
			m_r, d_r := math.frexp(rem_inv)
			igl_m = m_r
			igl_e = -gh_e + d_r
		} else if gl_m != 0.0 {
			m_g, d_g := math.frexp(-gl_m / (gh_m * gh_m))
			igl_m = m_g
			igl_e = gl_e - 2 * gh_e + d_g
		}
		mut num1 := modal_num_norm(v0, mw, ew, gh_m, gh_e, gl_m, gl_e, x0)
		mut num2 := modal_num_norm(-v0, mw, ew, igh_m, igh_e, igl_m, igl_e, -x0)
		// When either modal numerator cancels deeply (>35 bits lost), recover it via Vieta's exact
		// square-root-free polynomial Q = (v0 + k1*x0)*(v0 + k2*x0) divided by the uncancelled partner.
		if x0 != 0.0 && v0 != 0.0 {
			ln_v0 := math.log(math.abs(v0))
			ln_x0 := math.log(math.abs(x0))
			scale1 := if ln_v0 >= ln_x0 + ln_k2 { ln_v0 } else { ln_x0 + ln_k2 }
			scale2 := if ln_v0 >= ln_x0 + ln_k1 { ln_v0 } else { ln_x0 + ln_k1 }
			if (num1.sign == 0 || num1.ln < scale1 - 24.0) && num2.sign != 0 {
				q_term := exact_vieta_quad_q(x0, v0, omega0, zeta, true)
				// num1 = Q / (v0 + k1*x0) = Q / (-num2)
				num1 = if q_term.sign == 0 {
					LogTerm{}
				} else {
					LogTerm{
						sign: if q_term.sign == -num2.sign { i8(1) } else { i8(-1) }
						ln:   q_term.ln - num2.ln
					}
				}
			} else if (num2.sign == 0 || num2.ln < scale2 - 24.0) && num1.sign != 0 {
				q_term := exact_vieta_quad_q(x0, v0, omega0, zeta, false)
				// num2 = -(v0 + k1*x0) = -Q / (v0 + k2*x0) = -Q / num1
				num2 = if q_term.sign == 0 {
					LogTerm{}
				} else {
					LogTerm{
						sign: if q_term.sign == num1.sign { i8(-1) } else { i8(1) }
						ln:   q_term.ln - num1.ln
					}
				}
			}
		}
		c1 := log_term_shift(num1, -ln_d)
		c2 := log_term_shift(num2, -ln_d)
		tx1 := if math.is_inf(a1, 0) { LogTerm{} } else { log_term_shift(c1, -a1) }
		tx2 := if math.is_inf(a2, 0) { LogTerm{} } else { log_term_shift(c2, -a2) }
		x = log_term_to_f64(add_log_terms(tx1, tx2))

		tv1 := if math.is_inf(a1, 0) {
			LogTerm{}
		} else {
			log_term_neg(log_term_shift(c1, ln_k1 - a1))
		}
		tv2 := if math.is_inf(a2, 0) {
			LogTerm{}
		} else {
			log_term_neg(log_term_shift(c2, ln_k2 - a2))
		}
		v = log_term_to_f64(add_log_terms(tv1, tv2))
	} else {
		mut ln_f := 0.0
		mut ln_q1 := 0.0
		if ln_delta < -36.0 {
			ln_f = ln_t - a1
			ln_q1 = ln_a1
		} else {
			delta := math.exp(ln_delta)
			ln_one_minus_e := math.log(-math.expm1(-delta))
			ln_f = ln_one_minus_e - ln_d - a1
			ln_q1 = ln_one_minus_e - (math.log(2.0) + ln_s + 2.0 * ln_z + ln_1ps)
		}
		q1 := exp_clamped(ln_q1)
		tx0 := log_term_val(x0)
		tv0 := log_term_val(v0)

		tx1 := if math.is_inf(a1, 0) {
			LogTerm{}
		} else {
			log_term_shift(tx0, math.log(1.0 + q1) - a1)
		}
		tx2 := if math.is_inf(a1, 0) { LogTerm{} } else { log_term_shift(tv0, ln_f) }
		x = log_term_to_f64(add_log_terms(tx1, tx2))

		tv1 := if math.is_inf(a1, 0) {
			LogTerm{}
		} else {
			log_term_shift(log_term_neg(tx0), 2.0 * ln_w + ln_f)
		}
		tv2_fast := if math.is_inf(a2, 0) { LogTerm{} } else { log_term_shift(tv0, -a2) }
		tv2_slow := if math.is_inf(a1, 0) {
			LogTerm{}
		} else {
			log_term_shift(log_term_neg(tv0), ln_q1 - a1)
		}
		v = log_term_to_f64(add_3_log_terms(tv1, tv2_fast, tv2_slow))
	}

	if !is_finite_f64(x) || !is_finite_f64(v) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'spring evaluation overflowed finite range')
	}
	return SpringSample{
		position: x
		velocity: v
	}
}

// eval_cubic_bezier evaluates CSS cubic-bezier(x1, y1, x2, y2) at normalized time u in [0, 1].
// Uses safeguarded Newton-Raphson with strict bisection fallback so Y error stays < 1e-7
// even when dx/dt -> 0 at horizontal inflection points.
pub fn eval_cubic_bezier(u f64, x1 f64, y1 f64, x2 f64, y2 f64) !f64 {
	if !is_finite_f64(u) || !is_finite_f64(x1) || !is_finite_f64(y1) || !is_finite_f64(x2)
		|| !is_finite_f64(y2) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'cubic bezier inputs must be finite')
	}
	if u < 0.0 || u > 1.0 || x1 < 0.0 || x1 > 1.0 || x2 < 0.0 || x2 > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'cubic bezier u, x1, x2 must lie in [0, 1]')
	}
	if u == 0.0 {
		return 0.0
	}
	if u == 1.0 {
		return 1.0
	}
	cx := 3.0 * x1
	bx := 3.0 * (x2 - x1) - cx
	ax := 1.0 - cx - bx
	cy := 3.0 * y1
	by := 3.0 * (y2 - y1) - cy
	ay := 1.0 - cy - by

	mut lo := 0.0
	mut hi := 1.0
	mut t := u
	for iter := 0; iter < 64; iter++ {
		x := ((ax * t + bx) * t + cx) * t - u
		if x == 0.0 {
			break
		}
		dx := (3.0 * ax * t + 2.0 * bx) * t + cx
		if (hi - lo) <= 1e-13 || (math.abs(dx) > 1e-9 && math.abs(x) <= 1e-13 * math.abs(dx)) {
			break
		}
		if x < 0.0 {
			lo = t
		} else {
			hi = t
		}
		if iter < 10 && math.abs(dx) > 1e-12 {
			next_t := t - x / dx
			if next_t > lo && next_t < hi {
				t = next_t
				continue
			}
		}
		t = 0.5 * (lo + hi)
	}
	return ((ay * t + by) * t + cy) * t
}

// rubber_band_offset computes an odd, monotonic asymptotic resistance offset bounded to
// max_ratio * dim. All policy constants (dim, coeff, max_ratio) are explicit parameters
// with zero hidden magic defaults.
pub fn rubber_band_offset(distance f64, dim f64, coeff f64, max_ratio f64) !f64 {
	if !is_finite_f64(distance) || !is_finite_f64(dim) || !is_finite_f64(coeff)
		|| !is_finite_f64(max_ratio) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'rubber band inputs must be finite')
	}
	if dim <= 0.0 || coeff <= 0.0 || max_ratio <= 0.0 || max_ratio > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'rubber band requires dim > 0, coeff > 0, max_ratio in (0, 1]')
	}
	if distance == 0.0 {
		return 0.0
	}
	sign := if distance >= 0.0 { 1.0 } else { -1.0 }
	abs_d := math.abs(distance)
	raw := (1.0 - 1.0 / (abs_d * coeff / dim + 1.0)) * dim
	cap := dim * max_ratio
	return sign * if raw > cap { cap } else { raw }
}
