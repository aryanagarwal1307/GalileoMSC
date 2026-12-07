# Run with julia --startup-file=no --compiled-modules=existing --project=. scripts/check_msc_rejuvenation.jl
using GalileoMSC, Gen, Random, Test
using PhyBullet: pb

@gen function clause_without_observations(previous, capsule, params)
    clause_call = GalileoMSC.msc_clause_call(capsule)
    diff = {:msc_switch => capsule.id} ~ clause_call(previous, capsule, params)
    return diff
end

@testset "Collision-clause regeneration cancels its proposal density" begin
    scene = create_ramp_simulation(; mass_ratio=8.0)
    try
        Random.seed!(72)
        capsule = CollisionMSC(msc_capsule_id(:collision, 1, 2), 1, 2, 1, 1)
        params = MSCParams(collision_mass_log_std=1.5)
        trace = Gen.simulate(clause_without_observations, (scene.init_state, capsule, params))
        selection = Gen.select(:msc_switch => capsule.id => :clause)
        mass_address = :msc_switch => capsule.id => :clause => :obj => 1 => :mass

        for _ in 1:4
            candidate, log_accept = Gen.regenerate(trace, selection)
            @test candidate[mass_address] != trace[mass_address]
            @test log_accept ≈ 0.0 atol=1e-12
            trace = candidate
        end
    finally
        pb.disconnect(; physicsClientId=scene.client)
    end
end
