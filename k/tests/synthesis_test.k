import std;
import aster_core;

fn test_synthesis_requires_two_observation_waves() {
    var stage = policy::COLLECT;
    for i in 2 {
        assert(policy::after_wave(stage, false) == stage);
        stage = policy::after_wave(stage, true);
    }
    assert(stage == policy::CLASSIFY);
    assert(policy::after_wave(policy::INACTIVE, true) == policy::INACTIVE);
    assert(policy::after_wave(policy::SYNTHESIZE, true) == policy::FINALIZE);
    assert(policy::after_wave(policy::SYNTHESIZE, false) == policy::FINALIZE);
}

fn test_synthesis_classification_is_typed() {
    for intent in ["Explore", "Plan", "CodeReview"] {
        assert(pre_analysis::synthesis_intent(str("{\"intent\":\"", intent, "\"}")));
    }
    for invalid in ["", "Explore", "{}", "{\"intent\":false}", "{\"intent\":\"GeneralPurpose\"}", "{\"intent\":\"Explore later\"}"] {
        assert(!pre_analysis::synthesis_intent(invalid));
    }
}

fn test_finalization_rejects_calls_and_cancellation_before_journaling() {
    assert(policy::admit_model_turn(false, true, false));
    assert(policy::admit_model_turn(true, false, false));
    assert(!policy::admit_model_turn(true, true, false));
    assert(!policy::admit_model_turn(false, false, true));
    assert(!policy::admit_model_turn(false, true, true));
}
