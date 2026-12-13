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
	if math.abs(zeta - 1.0) <= spring_crit_eps {
		// Critically damped: x(t) = e^(-w*t) * (x0 + (v0 + w*x0)*t)
		arg := omega0 * dt_s
		if arg > 700.0 {
			return SpringSample{
				position: 0.0
				velocity: 0.0
			}
		}
		e := math.exp(-arg)
		b := v0 + omega0 * x0
		x := e * (x0 + b * dt_s)
		v := e * (b - omega0 * (x0 + b * dt_s))
		return SpringSample{
			position: x
			velocity: v
		}
	}
	if zeta < 1.0 {
		// Underdamped: x(t) = e^(-alpha*t) * (A*cos(wd*t) + B*sin(wd*t))
		alpha := zeta * omega0
		arg := alpha * dt_s
		if arg > 700.0 {
			return SpringSample{
				position: 0.0
				velocity: 0.0
			}
		}
		wd := omega0 * math.sqrt(1.0 - zeta * zeta)
		e := math.exp(-arg)
		a := x0
		b := (v0 + alpha * x0) / wd
		phase := wd * dt_s
		c := math.cos(phase)
		s := math.sin(phase)
		x := e * (a * c + b * s)
		v := e * ((b * wd - a * alpha) * c - (a * wd + b * alpha) * s)
		return SpringSample{
			position: x
			velocity: v
		}
	}
	// Overdamped: two negative real roots r1 > r2 (|r1| < |r2|)
	sd := math.sqrt(zeta * zeta - 1.0)
	r1 := -omega0 * (zeta - sd)
	r2 := -omega0 * (zeta + sd)
	diff := r1 - r2
	c1 := (v0 - r2 * x0) / diff
	c2 := (r1 * x0 - v0) / diff
	e1 := if (-r1 * dt_s) > 700.0 { 0.0 } else { math.exp(r1 * dt_s) }
	e2 := if (-r2 * dt_s) > 700.0 { 0.0 } else { math.exp(r2 * dt_s) }
	x := c1 * e1 + c2 * e2
	v := c1 * r1 * e1 + c2 * r2 * e2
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
