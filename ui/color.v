// Pure deterministic sRGB/linear/OKLab/OKLCH color mathematics and WCAG 2.1
// contrast verification for app.ui. Packed colors use straight 0xRRGGBBAA.
// The 256-entry u8 -> linear decode LUT is strictly separated from the exact
// piecewise linear -> sRGB encoding formula.
module ui

import base.errors
import math

pub const wcag_aa_normal = f64(4.5)
pub const wcag_aaa_normal = f64(7.0)
pub const wcag_aa_large = f64(3.0)

// Exact 256-entry IEC 61966-2-1 sRGB u8 -> linear f64 decode LUT.
const srgb_u8_to_linear_lut = [
	f64(0),
	0.00030352698354883752,
	0.00060705396709767503,
	0.00091058095064651249,
	0.0012141079341953501,
	0.0015176349177441874,
	0.001821161901293025,
	0.0021246888848418626,
	0.0024282158683907001,
	0.0027317428519395373,
	0.0030352698354883748,
	0.0033465357638991608,
	0.0036765073240474359,
	0.0040247170184963066,
	0.0043914420374102934,
	0.0047769534806937292,
	0.005181516702338386,
	0.0056053916242027229,
	0.0060488330228570539,
	0.0065120907925944752,
	0.0069954101872653869,
	0.0074990320432261753,
	0.0080231929853849943,
	0.0085681256180693069,
	0.0091340587022207872,
	0.0097212173202378491,
	0.010329823029626936,
	0.010960094006488246,
	0.011612245179743885,
	0.012286488356915872,
	0.012983032342173012,
	0.013702083047289686,
	0.014443843596092545,
	0.015208514422912709,
	0.015996293365509631,
	0.016807375752887384,
	0.017641954488384078,
	0.018500220128379697,
	0.019382360956935723,
	0.020288563056652401,
	0.021219010376003555,
	0.022173884793387381,
	0.02315336617811041,
	0.024157632448504756,
	0.02518685962736163,
	0.026241221894849898,
	0.027320891639074894,
	0.028426039504420793,
	0.0295568344378088,
	0.030713443732993635,
	0.031896033073011532,
	0.033104766570885055,
	0.03433980680868217,
	0.035601314875020343,
	0.036889450401100039,
	0.038204371595346502,
	0.039546235276732837,
	0.040915196906853191,
	0.042311410620809675,
	0.043735029256973465,
	0.045186204385675541,
	0.046665086336880095,
	0.048171824226889419,
	0.049706565984127232,
	0.051269458374043238,
	0.052860647023180246,
	0.054480276442442369,
	0.056128490049600091,
	0.057805430191067229,
	0.059511238162981199,
	0.061246054231617608,
	0.063010017653167674,
	0.064803266692905773,
	0.066625938643772892,
	0.068478169844400166,
	0.070360095696595876,
	0.072271850682317479,
	0.074213568380149628,
	0.076185381481307851,
	0.078187421805186327,
	0.080219820314468324,
	0.082282707129814794,
	0.084376211544148816,
	0.086500462036549763,
	0.088655586285772942,
	0.090841711183407683,
	0.093058962846687451,
	0.095307466630964705,
	0.097587347141862457,
	0.099898728247113891,
	0.10224173308810132,
	0.10461648409110419,
	0.10702310297826761,
	0.10946171077829933,
	0.1119324278369056,
	0.11443537382697373,
	0.11697066775851084,
	0.11953842798834562,
	0.12213877222960187,
	0.12477181756095049,
	0.12743768043564743,
	0.13013647669036429,
	0.13286832155381798,
	0.13563332965520566,
	0.13843161503245183,
	0.14126329114027164,
	0.14412847085805777,
	0.14702726649759498,
	0.14995978981060856,
	0.15292615199615017,
	0.1559264637078274,
	0.15896083506088041,
	0.16202937563911099,
	0.16513219450166761,
	0.16826940018969075,
	0.17144110073282259,
	0.17464740365558504,
	0.17788841598362912,
	0.18116424424986022,
	0.184474994500441,
	0.18782077230067787,
	0.19120168274079138,
	0.1946178304415758,
	0.19806931955994886,
	0.20155625379439707,
	0.20507873639031693,
	0.20863687014525575,
	0.21223075741405523,
	0.21586050011389926,
	0.21952619972926921,
	0.2232279573168085,
	0.22696587351009836,
	0.23074004852434915,
	0.23455058216100522,
	0.238397573812271,
	0.24228112246555486,
	0.24620132670783548,
	0.25015828472995344,
	0.25415209433082675,
	0.25818285292159582,
	0.26225065752969623,
	0.26635560480286247,
	0.27049779101306581,
	0.27467731206038465,
	0.2788942634768104,
	0.28314874042999211,
	0.28744083772691748,
	0.29177064981753587,
	0.29613827079832111,
	0.3005437944157765,
	0.30498731406988627,
	0.30946892281750854,
	0.31398871337571754,
	0.31854677812509186,
	0.32314320911295075,
	0.32777809805654218,
	0.33245153634617935,
	0.33716361504833037,
	0.34191442490866092,
	0.3467040563550296,
	0.35153259950043936,
	0.35640014414594351,
	0.3613067797835095,
	0.36625259559883949,
	0.37123768047414912,
	0.3762621229909065,
	0.38132601143253014,
	0.38642943378704903,
	0.39157247774972326,
	0.39675523072562685,
	0.40197777983219579,
	0.4072402119017367,
	0.41254261348390375,
	0.41788507084813747,
	0.42326766998607168,
	0.42869049661390662,
	0.43415363617474895,
	0.43965717384091879,
	0.44520119451622786,
	0.45078578283822346,
	0.45641102318040466,
	0.46207699965440707,
	0.46778379611215898,
	0.47353149614800955,
	0.4793201831008268,
	0.48514994005607037,
	0.49102084984783562,
	0.49693299506087041,
	0.50288645803256871,
	0.50888132085493376,
	0.51491766537652139,
	0.5209955732043543,
	0.52711512570581309,
	0.53327640401050524,
	0.53947948901210718,
	0.5457244613701866,
	0.55201140151200012,
	0.55834038963426791,
	0.56471150570492923,
	0.57112482946487308,
	0.57758044042965062,
	0.5840784178911641,
	0.59061884091933692,
	0.59720178836376336,
	0.60382733885533779,
	0.61049557080786476,
	0.61720656241965111,
	0.62396039167507611,
	0.63075713634614683,
	0.63759687399403264,
	0.64447968197058214,
	0.65140563741982416,
	0.65837481727944847,
	0.66538729828227205,
	0.67244315695768753,
	0.67954246963309384,
	0.6866853124353135,
	0.69387176129198991,
	0.70110189193297312,
	0.70837577989168676,
	0.71569350050648073,
	0.72305512892196933,
	0.73046074009035367,
	0.73791040877273084,
	0.74540420954038744,
	0.75294221677607787,
	0.76052450467529242,
	0.76815114724750699,
	0.7758222183174236,
	0.78353779152619352,
	0.79129794033263023,
	0.79910273801440901,
	0.8069522576692516,
	0.81484657221610124,
	0.82278575439628354,
	0.83076987677465464,
	0.83879901174074001,
	0.84687323150985805,
	0.85499260812423383,
	0.86315721345410235,
	0.87136711919879717,
	0.87962239688783173,
	0.88792311788196632,
	0.89626935337426639,
	0.90466117439114957,
	0.9130986517934192,
	0.92158185627729461,
	0.93011085837542373,
	0.938685728457888,
	0.94730653673319987,
	0.95597335324928612,
	0.96468624789446511,
	0.97344529039841254,
	0.98225055033311715,
	0.99110209711382979,
	1,
]!

// LinearRgb holds scene-linear sRGB channels in [0, 1] (or extended range during conversion).
pub struct LinearRgb {
pub:
	r f64
	g f64
	b f64
}

// Oklab holds perceptual OKLab coordinates (Bjorn Ottosson / CSS Color 4).
pub struct Oklab {
pub:
	l f64
	a f64
	b f64
}

// Oklch holds cylindrical OKLCH coordinates with hue h_rad in [0, 2*pi).
pub struct Oklch {
pub:
	l     f64
	c     f64
	h_rad f64
}

// srgb_u8_to_linear decodes an 8-bit sRGB channel via the exact 256-entry LUT.
pub fn srgb_u8_to_linear(v u8) f64 {
	return srgb_u8_to_linear_lut[int(v)]
}

// linear_to_srgb_u8 encodes a linear-light channel to 8-bit sRGB using the exact
// IEC 61966-2-1 piecewise transfer function (never an 8-bit quantized LUT).
pub fn linear_to_srgb_u8(c f64) u8 {
	if !is_finite_f64(c) || c <= 0.0 {
		return 0
	}
	if c >= 1.0 {
		return 255
	}
	s := if c <= 0.0031308 { 12.92 * c } else { 1.055 * math.pow(c, 1.0 / 2.4) - 0.055 }
	rounded := math.round(s * 255.0)
	if rounded <= 0.0 {
		return 0
	}
	if rounded >= 255.0 {
		return 255
	}
	return u8(rounded)
}

// linear_srgb_to_oklab converts linear sRGB into perceptual OKLab (CSS Color 4 matrices).
pub fn linear_srgb_to_oklab(rgb LinearRgb) Oklab {
	l := 0.4122214708 * rgb.r + 0.5363325363 * rgb.g + 0.0514459929 * rgb.b
	m := 0.2119034982 * rgb.r + 0.6806995451 * rgb.g + 0.1073969566 * rgb.b
	s := 0.0883024619 * rgb.r + 0.2817188376 * rgb.g + 0.6299787005 * rgb.b
	l_ := math.cbrt(l)
	m_ := math.cbrt(m)
	s_ := math.cbrt(s)
	return Oklab{
		l: 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
		a: 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
		b: 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
	}
}

// oklab_to_linear_srgb converts perceptual OKLab back to linear sRGB.
pub fn oklab_to_linear_srgb(lab Oklab) LinearRgb {
	l_ := lab.l + 0.3963377774 * lab.a + 0.2158037573 * lab.b
	m_ := lab.l - 0.1055613458 * lab.a - 0.0638541728 * lab.b
	s_ := lab.l - 0.0894841775 * lab.a - 1.2914855480 * lab.b
	l3 := l_ * l_ * l_
	m3 := m_ * m_ * m_
	s3 := s_ * s_ * s_
	return LinearRgb{
		r: 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
		g: -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
		b: -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3
	}
}

// oklab_to_oklch converts Cartesian OKLab to cylindrical OKLCH with h_rad in [0, 2*pi).
pub fn oklab_to_oklch(lab Oklab) Oklch {
	c := math.hypot(lab.a, lab.b)
	if c == 0.0 {
		return Oklch{
			l:     lab.l
			c:     0.0
			h_rad: 0.0
		}
	}
	mut h := math.atan2(lab.b, lab.a)
	if !is_finite_f64(h) {
		h = 0.0
	} else {
		if h < 0.0 {
			h += 2.0 * math.pi
		}
		if h >= 2.0 * math.pi {
			h = 0.0
		}
	}
	return Oklch{
		l:     lab.l
		c:     c
		h_rad: h
	}
}

// oklch_to_oklab converts cylindrical OKLCH back to Cartesian OKLab.
pub fn oklch_to_oklab(lch Oklch) Oklab {
	return Oklab{
		l: lch.l
		a: lch.c * math.cos(lch.h_rad)
		b: lch.c * math.sin(lch.h_rad)
	}
}

fn round_u8_unit(v f64) u8 {
	if !is_finite_f64(v) || v <= 0.0 {
		return 0
	}
	if v >= 1.0 {
		return 255
	}
	r := math.round(v * 255.0)
	if r <= 0.0 {
		return 0
	}
	if r >= 255.0 {
		return 255
	}
	return u8(r)
}

// lerp_rgba_premul_oklab interpolates packed straight 0xRRGGBBAA colors in premultiplied
// OKLab space (CSS Color 4). Rejects non-finite t with err_invalid_input; clamps finite t
// to [0, 1]. Prevents dark fringes when interpolating from/to alpha == 0.
pub fn lerp_rgba_premul_oklab(from u32, to u32, t f64) !u32 {
	if !is_finite_f64(t) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'color interpolation factor must be finite')
	}
	if t <= 0.0 {
		return from
	}
	if t >= 1.0 {
		return to
	}
	fa := f64(from & 0xff) / 255.0
	ta := f64(to & 0xff) / 255.0
	out_a := fa + (ta - fa) * t
	if out_a <= 1e-6 {
		return u32(0)
	}
	// Carry opaque endpoint RGB unchanged when the other endpoint is fully transparent (zero dark fringe).
	if fa <= 1e-6 {
		a8 := round_u8_unit(out_a)
		return (to & 0xffffff00) | u32(a8)
	}
	if ta <= 1e-6 {
		a8 := round_u8_unit(out_a)
		return (from & 0xffffff00) | u32(a8)
	}
	f_lin := LinearRgb{
		r: srgb_u8_to_linear(u8((from >> 24) & 0xff))
		g: srgb_u8_to_linear(u8((from >> 16) & 0xff))
		b: srgb_u8_to_linear(u8((from >> 8) & 0xff))
	}
	t_lin := LinearRgb{
		r: srgb_u8_to_linear(u8((to >> 24) & 0xff))
		g: srgb_u8_to_linear(u8((to >> 16) & 0xff))
		b: srgb_u8_to_linear(u8((to >> 8) & 0xff))
	}
	f_lab := linear_srgb_to_oklab(f_lin)
	t_lab := linear_srgb_to_oklab(t_lin)
	w0 := fa * (1.0 - t)
	w1 := ta * t
	out_lab := Oklab{
		l: (f_lab.l * w0 + t_lab.l * w1) / out_a
		a: (f_lab.a * w0 + t_lab.a * w1) / out_a
		b: (f_lab.b * w0 + t_lab.b * w1) / out_a
	}
	out_lin := oklab_to_linear_srgb(out_lab)
	r8 := linear_to_srgb_u8(out_lin.r)
	g8 := linear_to_srgb_u8(out_lin.g)
	b8 := linear_to_srgb_u8(out_lin.b)
	a8 := round_u8_unit(out_a)
	return (u32(r8) << 24) | (u32(g8) << 16) | (u32(b8) << 8) | u32(a8)
}

// premul_over_rgba8 performs Porter-Duff source-over compositing on packed straight 0xRRGGBBAA
// colors via premultiplied channel arithmetic and returns packed straight 0xRRGGBBAA.
pub fn premul_over_rgba8(src_rgba u32, dst_rgba u32) u32 {
	sa := src_rgba & 0xff
	if sa == 255 {
		return src_rgba
	}
	if sa == 0 {
		return dst_rgba
	}
	da := dst_rgba & 0xff
	if da == 0 {
		return src_rgba
	}
	sa_f := f64(sa) / 255.0
	da_f := f64(da) / 255.0
	inv_sa := 1.0 - sa_f
	out_a := sa_f + da_f * inv_sa
	if out_a <= 1e-9 {
		return u32(0)
	}
	sr := f64((src_rgba >> 24) & 0xff) / 255.0
	sg := f64((src_rgba >> 16) & 0xff) / 255.0
	sb := f64((src_rgba >> 8) & 0xff) / 255.0
	dr := f64((dst_rgba >> 24) & 0xff) / 255.0
	dg := f64((dst_rgba >> 16) & 0xff) / 255.0
	db := f64((dst_rgba >> 8) & 0xff) / 255.0
	or_c := (sr * sa_f + dr * da_f * inv_sa) / out_a
	og_c := (sg * sa_f + dg * da_f * inv_sa) / out_a
	ob_c := (sb * sa_f + db * da_f * inv_sa) / out_a
	return (u32(round_u8_unit(or_c)) << 24) | (u32(round_u8_unit(og_c)) << 16) | (u32(round_u8_unit(ob_c)) << 8) | u32(round_u8_unit(out_a))
}

fn relative_luminance_opaque(rgba u32) f64 {
	r := srgb_u8_to_linear(u8((rgba >> 24) & 0xff))
	g := srgb_u8_to_linear(u8((rgba >> 16) & 0xff))
	b := srgb_u8_to_linear(u8((rgba >> 8) & 0xff))
	return 0.2126 * r + 0.7152 * g + 0.0722 * b
}

// wcag_contrast_ratio computes the WCAG 2.1 contrast ratio in [1.0, 21.0] for two opaque
// 0xRRGGBBAA colors. Fails closed with err_accessibility_invalid if either alpha < 255.
pub fn wcag_contrast_ratio(fg_rgba u32, bg_rgba u32) !f64 {
	if (fg_rgba & 0xff) < 255 || (bg_rgba & 0xff) < 255 {
		return errors.new_literal(err_accessibility_invalid, .invalid_input, 'wcag contrast ratio requires opaque colors (alpha == 255)')
	}
	l1 := relative_luminance_opaque(fg_rgba)
	l2 := relative_luminance_opaque(bg_rgba)
	hi := if l1 >= l2 { l1 } else { l2 }
	lo := if l1 >= l2 { l2 } else { l1 }
	return (hi + 0.05) / (lo + 0.05)
}

// meets_wcag_contrast reports whether two opaque 0xRRGGBBAA colors satisfy contrast >= min_ratio.
// Rejects non-finite or out-of-range min_ratio (must lie in [1.0, 21.0]) and non-opaque colors.
pub fn meets_wcag_contrast(fg_rgba u32, bg_rgba u32, min_ratio f64) !bool {
	if !is_finite_f64(min_ratio) || min_ratio < 1.0 || min_ratio > 21.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'wcag min_ratio must be finite in [1.0, 21.0]')
	}
	ratio := wcag_contrast_ratio(fg_rgba, bg_rgba)!
	return ratio >= min_ratio
}
