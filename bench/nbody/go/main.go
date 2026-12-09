package main

import (
	"fmt"
	"math"
)

const (
	pi          float64 = 3.141592653589793
	solarMass   float64 = 4 * pi * pi
	daysPerYear float64 = 365.24
	steps               = 5_000_000
)

type vec3 struct{ x, y, z float64 }

func (v vec3) add(w vec3) vec3 { return vec3{v.x + w.x, v.y + w.y, v.z + w.z} }
func (v vec3) sub(w vec3) vec3 { return vec3{v.x - w.x, v.y - w.y, v.z - w.z} }
func (v vec3) scale(factor float64) vec3 {
	return vec3{v.x * factor, v.y * factor, v.z * factor}
}
func (v vec3) lengthSquared() float64 { return v.x*v.x + v.y*v.y + v.z*v.z }

type body struct {
	position, velocity vec3
	mass               float64
}

func solarSystem() [5]body {
	return [5]body{
		{mass: solarMass}, // Sun
		{ // Jupiter
			position: vec3{4.84143144246472090e+00, -1.16032004402742839e+00, -1.03622044471123109e-01},
			velocity: vec3{1.66007664274403694e-03, 7.69901118419740425e-03, -6.90460016972063023e-05}.scale(daysPerYear),
			mass:     9.54791938424326609e-04 * solarMass,
		},
		{ // Saturn
			position: vec3{8.34336671824457987e+00, 4.12479856412430479e+00, -4.03523417114321381e-01},
			velocity: vec3{-2.76742510726862411e-03, 4.99852801234917238e-03, 2.30417297573763929e-05}.scale(daysPerYear),
			mass:     2.85885980666130812e-04 * solarMass,
		},
		{ // Uranus
			position: vec3{1.28943695621391310e+01, -1.51111514016986312e+01, -2.23307578892655734e-01},
			velocity: vec3{2.96460137564761618e-03, 2.37847173959480950e-03, -2.96589568540237556e-05}.scale(daysPerYear),
			mass:     4.36624404335156298e-05 * solarMass,
		},
		{ // Neptune
			position: vec3{1.53796971148509165e+01, -2.59193146099879641e+01, 1.79258772950371181e-01},
			velocity: vec3{2.68067772490389322e-03, 1.62824170038242295e-03, -9.51592254519715870e-05}.scale(daysPerYear),
			mass:     5.15138902046611451e-05 * solarMass,
		},
	}
}

func offsetMomentum(bodies []body) {
	var momentum vec3
	for _, b := range bodies {
		momentum = momentum.add(b.velocity.scale(b.mass))
	}
	bodies[0].velocity = vec3{-momentum.x / solarMass, -momentum.y / solarMass, -momentum.z / solarMass}
}

func advance(bodies []body, dt float64) {
	for i := range bodies {
		a := &bodies[i]
		for j := i + 1; j < len(bodies); j++ {
			b := &bodies[j]
			delta := a.position.sub(b.position)
			distance := math.Sqrt(delta.lengthSquared())
			magnitude := dt / (distance * distance * distance)
			a.velocity = a.velocity.sub(delta.scale(b.mass).scale(magnitude))
			b.velocity = b.velocity.add(delta.scale(a.mass).scale(magnitude))
		}
	}
	for i := range bodies {
		b := &bodies[i]
		b.position = b.position.add(b.velocity.scale(dt))
	}
}

func energy(bodies []body) float64 {
	var total float64
	for i, a := range bodies {
		total += 0.5 * a.mass * a.velocity.lengthSquared()
		for _, b := range bodies[i+1:] {
			distance := math.Sqrt(a.position.sub(b.position).lengthSquared())
			total -= a.mass * b.mass / distance
		}
	}
	return total
}

func main() {
	bodies := solarSystem()
	offsetMomentum(bodies[:])
	fmt.Printf("%.9f\n", energy(bodies[:]))
	for range steps {
		advance(bodies[:], 0.01)
	}
	fmt.Printf("%.9f\n", energy(bodies[:]))
}
