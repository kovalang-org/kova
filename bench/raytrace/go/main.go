// Idiomatic Go port of the final scene in "Ray Tracing in One Weekend", book 1.
// 200×112 pixels, 4 samples per pixel, depth 50, seed 42.
// Prints width, height and the FNV-1a checksum of the RGB bytes.
package main

import (
	"fmt"
	"math"
	"math/bits"
)

// Explicit float64 conversions at multiply-add boundaries prevent FP contraction.
type vec3 struct{ x, y, z float64 }

func (v vec3) add(w vec3) vec3 { return vec3{v.x + w.x, v.y + w.y, v.z + w.z} }
func (v vec3) sub(w vec3) vec3 { return vec3{v.x - w.x, v.y - w.y, v.z - w.z} }
func (v vec3) mul(w vec3) vec3 { return vec3{v.x * w.x, v.y * w.y, v.z * w.z} }
func (v vec3) scale(t float64) vec3 {
	return vec3{float64(v.x * t), float64(v.y * t), float64(v.z * t)}
}
func (v vec3) neg() vec3 { return vec3{-v.x, -v.y, -v.z} }
func (v vec3) dot(w vec3) float64 {
	return float64(v.x*w.x) + float64(v.y*w.y) + float64(v.z*w.z)
}
func (v vec3) cross(w vec3) vec3 {
	return vec3{
		float64(v.y*w.z) - float64(v.z*w.y),
		float64(v.z*w.x) - float64(v.x*w.z),
		float64(v.x*w.y) - float64(v.y*w.x),
	}
}
func (v vec3) lengthSquared() float64 { return v.dot(v) }
func (v vec3) length() float64        { return math.Sqrt(v.lengthSquared()) }
func (v vec3) unit() vec3             { return v.scale(1.0 / v.length()) }
func (v vec3) nearZero() bool {
	const epsilon = 1e-8
	return math.Abs(v.x) < epsilon && math.Abs(v.y) < epsilon && math.Abs(v.z) < epsilon
}
func (v vec3) reflect(normal vec3) vec3 {
	return v.sub(normal.scale(2.0 * v.dot(normal)))
}
func (v vec3) refract(normal vec3, eta float64) vec3 {
	cosTheta := min(v.neg().dot(normal), 1.0)
	perpendicular := v.add(normal.scale(cosTheta)).scale(eta)
	parallel := normal.scale(-math.Sqrt(math.Abs(1.0 - perpendicular.lengthSquared())))
	return perpendicular.add(parallel)
}

// xoshiro256** with SplitMix64 seeding.
type rng struct{ a, b, c, d uint64 }

func splitMix(s *uint64) uint64 {
	*s += 0x9e3779b97f4a7c15
	z := *s
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return z ^ (z >> 31)
}

func newRNG(seed uint64) rng {
	return rng{splitMix(&seed), splitMix(&seed), splitMix(&seed), splitMix(&seed)}
}

func (r *rng) nextUint64() uint64 {
	n := bits.RotateLeft64(r.b*5, 7) * 9
	t := r.b << 17
	r.c ^= r.a
	r.d ^= r.b
	r.b ^= r.c
	r.a ^= r.d
	r.c ^= t
	r.d = bits.RotateLeft64(r.d, 45)
	return n
}

func (r *rng) nextFloat64() float64 { return float64(r.nextUint64()>>11) / 9007199254740992.0 }
func (r *rng) between(lo, hi float64) float64 {
	return lo + float64((hi-lo)*r.nextFloat64())
}

func randomVec(r *rng, lo, hi float64) vec3 {
	return vec3{r.between(lo, hi), r.between(lo, hi), r.between(lo, hi)}
}

func randomUnitVector(r *rng) vec3 {
	for {
		p := randomVec(r, -1.0, 1.0)
		lengthSquared := p.lengthSquared()
		if 1e-160 < lengthSquared && lengthSquared <= 1.0 {
			return p.scale(1.0 / math.Sqrt(lengthSquared))
		}
	}
}

func randomInUnitDisk(r *rng) vec3 {
	for {
		p := vec3{r.between(-1.0, 1.0), r.between(-1.0, 1.0), 0.0}
		if p.lengthSquared() < 1.0 {
			return p
		}
	}
}

type ray struct{ origin, dir vec3 }

func (r ray) at(t float64) vec3 { return r.origin.add(r.dir.scale(t)) }

type materialKind uint8

const (
	lambertian materialKind = iota
	metal
	dielectric
)

type material struct {
	kind     materialKind
	albedo   vec3
	fuzz, ri float64
}

type sphere struct {
	center vec3
	radius float64
	mat    material
}

type hitRecord struct {
	point, normal vec3
	mat           material
	t             float64
	frontFace     bool
}

// intersect finds the nearest ray parameter in the open interval (tMin, tMax).
func (s *sphere) intersect(r ray, tMin, tMax float64) (float64, bool) {
	oc := s.center.sub(r.origin)
	a := r.dir.lengthSquared()
	h := r.dir.dot(oc)
	c := oc.lengthSquared() - float64(s.radius*s.radius)
	discriminant := float64(h*h) - float64(a*c)
	if discriminant < 0.0 {
		return 0, false
	}
	halfSpan := math.Sqrt(discriminant)
	root := (h - halfSpan) / a
	if root <= tMin || tMax <= root {
		root = (h + halfSpan) / a
		if root <= tMin || tMax <= root {
			return 0, false
		}
	}
	return root, true
}

func (s *sphere) hitAt(r ray, t float64) hitRecord {
	point := r.at(t)
	normal := point.sub(s.center).scale(1.0 / s.radius)
	frontFace := r.dir.dot(normal) < 0.0
	if !frontFace {
		normal = normal.neg()
	}
	return hitRecord{point: point, normal: normal, mat: s.mat, t: t, frontFace: frontFace}
}

type world []sphere

func (w world) hit(r ray, tMin, tMax float64) (hitRecord, bool) {
	var nearest hitRecord
	found := false
	closest := tMax
	for i := range w {
		s := &w[i]
		if t, ok := s.intersect(r, tMin, closest); ok {
			nearest, found = s.hitAt(r, t), true
			closest = t
		}
	}
	return nearest, found
}

// Schlick's approximation for reflection from glass.
func reflectance(cosine, ri float64) float64 {
	r0 := (1.0 - ri) / (1.0 + ri)
	r0 = float64(r0 * r0)
	x := 1.0 - cosine
	x2 := x * x
	return r0 + float64((1.0-r0)*(x2*x2*x))
}

func (m *material) scatter(in ray, h *hitRecord, rng *rng) (vec3, ray, bool) {
	attenuation := m.albedo
	var dir vec3
	switch m.kind {
	case lambertian:
		dir = h.normal.add(randomUnitVector(rng))
		if dir.nearZero() {
			dir = h.normal
		}
	case metal:
		reflected := in.dir.reflect(h.normal)
		dir = reflected.unit().add(randomUnitVector(rng).scale(m.fuzz))
		if dir.dot(h.normal) <= 0.0 {
			return vec3{}, ray{}, false
		}
	case dielectric:
		attenuation = vec3{1, 1, 1}
		ri := m.ri
		if h.frontFace {
			ri = 1.0 / ri
		}
		unitDir := in.dir.unit()
		cosTheta := min(unitDir.neg().dot(h.normal), 1.0)
		sinTheta := math.Sqrt(1.0 - float64(cosTheta*cosTheta))
		if ri*sinTheta > 1.0 || reflectance(cosTheta, ri) > rng.nextFloat64() {
			dir = unitDir.reflect(h.normal)
		} else {
			dir = unitDir.refract(h.normal, ri)
		}
	default:
		return vec3{}, ray{}, false
	}
	return attenuation, ray{origin: h.point, dir: dir}, true
}

func (r ray) color(depth int, w world, rng *rng) vec3 {
	if depth == 0 {
		return vec3{}
	}
	if h, ok := w.hit(r, 0.001, math.Inf(1)); ok {
		attenuation, scattered, ok := h.mat.scatter(r, &h, rng)
		if !ok {
			return vec3{}
		}
		return attenuation.mul(scattered.color(depth-1, w, rng))
	}
	a := 0.5 * (r.dir.unit().y + 1.0)
	white, blue := vec3{1, 1, 1}, vec3{0.5, 0.7, 1}
	return white.scale(1.0 - a).add(blue.scale(a))
}

func randomScene(rng *rng) world {
	w := make(world, 0, 600)
	w = append(w, sphere{
		center: vec3{0, -1000, 0}, radius: 1000,
		mat: material{kind: lambertian, albedo: vec3{0.5, 0.5, 0.5}},
	})
	for a := -11; a < 11; a++ {
		for b := -11; b < 11; b++ {
			choose := rng.nextFloat64()
			x := float64(a) + float64(0.9*rng.nextFloat64())
			z := float64(b) + float64(0.9*rng.nextFloat64())
			center := vec3{x, 0.2, z}
			if center.sub(vec3{4, 0.2, 0}).length() <= 0.9 {
				continue
			}
			var m material
			switch {
			case choose < 0.8:
				p := randomVec(rng, 0, 1)
				q := randomVec(rng, 0, 1)
				m = material{kind: lambertian, albedo: p.mul(q)}
			case choose < 0.95:
				albedo := randomVec(rng, 0.5, 1)
				fuzz := rng.between(0, 0.5)
				m = material{kind: metal, albedo: albedo, fuzz: fuzz}
			default:
				m = material{kind: dielectric, ri: 1.5}
			}
			w = append(w, sphere{center: center, radius: 0.2, mat: m})
		}
	}
	return append(w,
		sphere{center: vec3{0, 1, 0}, radius: 1, mat: material{kind: dielectric, ri: 1.5}},
		sphere{center: vec3{-4, 1, 0}, radius: 1, mat: material{kind: lambertian, albedo: vec3{0.4, 0.2, 0.1}}},
		sphere{center: vec3{4, 1, 0}, radius: 1, mat: material{kind: metal, albedo: vec3{0.7, 0.6, 0.5}}},
	)
}

type camera struct {
	width, height, samplesPerPixel, maxDepth int
	center, pixel00                          vec3
	pixelDeltaU, pixelDeltaV                 vec3
	defocusDiskU, defocusDiskV               vec3
}

func newCamera(width, height, samplesPerPixel, maxDepth int) camera {
	focusDistance := 10.0
	center, lookAt, up := vec3{13, 2, 3}, vec3{}, vec3{0, 1, 0}
	// Precomputed tan of half the vertical field of view (20°) and defocus angle (0.6°).
	halfFOVTangent := 0.17632698070846498
	viewportHeight := 2.0 * halfFOVTangent * focusDistance
	viewportWidth := viewportHeight * (float64(width) / float64(height))
	w := center.sub(lookAt).unit()
	u := up.cross(w).unit()
	v := w.cross(u)
	viewportU := u.scale(viewportWidth)
	viewportV := v.neg().scale(viewportHeight)
	pixelDeltaU := viewportU.scale(1.0 / float64(width))
	pixelDeltaV := viewportV.scale(1.0 / float64(height))
	upperLeft := center.sub(w.scale(focusDistance)).sub(viewportU.scale(0.5)).sub(viewportV.scale(0.5))
	pixel00 := upperLeft.add(pixelDeltaU.add(pixelDeltaV).scale(0.5))
	defocusRadius := focusDistance * 0.005236035605700127
	return camera{
		width: width, height: height, samplesPerPixel: samplesPerPixel, maxDepth: maxDepth,
		center: center, pixel00: pixel00,
		pixelDeltaU: pixelDeltaU, pixelDeltaV: pixelDeltaV,
		defocusDiskU: u.scale(defocusRadius), defocusDiskV: v.scale(defocusRadius),
	}
}

func (c *camera) sampleRay(column, row int, rng *rng) ray {
	dx, dy := rng.nextFloat64()-0.5, rng.nextFloat64()-0.5
	sample := c.pixel00.add(c.pixelDeltaU.scale(float64(column) + dx)).add(c.pixelDeltaV.scale(float64(row) + dy))
	p := randomInUnitDisk(rng)
	origin := c.center.add(c.defocusDiskU.scale(p.x)).add(c.defocusDiskV.scale(p.y))
	return ray{origin: origin, dir: sample.sub(origin)}
}

// Hash the pixels in row-major order without storing the image.
func (c *camera) render(w world, rng *rng) uint64 {
	checksum := uint64(0xcbf29ce484222325)
	scale := 1.0 / float64(c.samplesPerPixel)
	for row := range c.height {
		for column := range c.width {
			var color vec3
			for range c.samplesPerPixel {
				r := c.sampleRay(column, row, rng)
				color = color.add(r.color(c.maxDepth, w, rng))
			}
			rgb := color.scale(scale)
			for _, channel := range [...]float64{rgb.x, rgb.y, rgb.z} {
				checksum = hashByte(checksum, toByte(channel))
			}
		}
	}
	return checksum
}

func toByte(linear float64) byte {
	gamma := 0.0
	if linear > 0.0 {
		gamma = math.Sqrt(linear)
	}
	return byte(256.0 * min(max(gamma, 0.0), 0.999))
}

func hashByte(checksum uint64, b byte) uint64 {
	return (checksum ^ uint64(b)) * 0x100000001b3
}

func main() {
	rng := newRNG(42)
	w := randomScene(&rng)
	cam := newCamera(200, 112, 4, 50)
	fmt.Printf("%d %d %d\n", cam.width, cam.height, cam.render(w, &rng))
}
