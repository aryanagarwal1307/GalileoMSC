# Run with julia --startup-file=no --compiled-modules=existing --project=. scripts/check_model_clock.jl
using Test
using PhyBullet: BulletSim, BulletState, RigidBody, pb
import PhySMC

@testset "Default model clock against constant-speed motion" begin
    client = pb.connect(pb.DIRECT)
    try
        sim = BulletSim(; client)
        engine = pb.getPhysicsEngineParameters(; physicsClientId=client)
        @test engine["fixedTimeStep"] == sim.pb_timestep
        @test engine["numSubSteps"] == 0
        ticks_per_step = Int(sim.step_dur / sim.pb_timestep)
        @test ticks_per_step == 4

        # A lone body at 1 m/s with no forces travels one meter per simulated second.
        pb.setGravity(0, 0, 0; physicsClientId=client)
        shape = pb.createCollisionShape(pb.GEOM_SPHERE; radius=0.1, physicsClientId=client)
        body = pb.createMultiBody(; baseMass=1.0, baseCollisionShapeIndex=shape, physicsClientId=client)
        pb.changeDynamics(body, -1; linearDamping=0.0, angularDamping=0.0, physicsClientId=client)
        pb.resetBaseVelocity(body; linearVelocity=[1.0, 0.0, 0.0], physicsClientId=client)
        initial = BulletState(sim, [RigidBody(body)])
        x0 = only(initial.kinematics).position[1]

        @testset "Direct PyBullet control" begin
            for interval in 1:60
                for _ in 1:ticks_per_step
                    pb.stepSimulation(; physicsClientId=client)
                end
                if interval in (1, 60)
                    position, _ = pb.getBasePositionAndOrientation(body; physicsClientId=client)
                    @test position[1] - x0 ≈ interval * sim.step_dur atol=1e-12
                end
            end
        end

        # PhySMC.step synchronizes the engine to the supplied state before stepping.
        @testset "Model transition" begin
            state = initial
            for interval in 1:60
                state = PhySMC.step(sim, state)
                if interval in (1, 60)
                    displacement = only(state.kinematics).position[1] - x0
                    @test displacement ≈ interval * sim.step_dur atol=1e-12
                end
            end
        end
    finally
        pb.disconnect(; physicsClientId=client)
    end
end
