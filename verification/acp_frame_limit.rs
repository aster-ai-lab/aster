#[path = "../crates/terminal/crates/codegen/aster-acp-lib/src/line_reader/line_limit.rs"]
mod production;

mod bmc_proofs {
    use super::production::{MAX_LINE_SIZE, frame_fits};

    #[kani::proof]
    fn frame_size_matches_ndjson_limit() {
        // Both counters are symbolic over the full native usize range.
        let buffered: usize = kani::any();
        let incoming: usize = kani::any();
        let total = buffered as u128 + incoming as u128;
        let maximum = MAX_LINE_SIZE as u128;
        let admitted = frame_fits(buffered, incoming);

        kani::cover!(true, "body reached");
        kani::cover!(total < maximum && admitted, "below the limit");
        kani::cover!(total == maximum && admitted, "exactly the limit");
        kani::cover!(total == maximum + 1 && !admitted, "one byte over");
        kani::cover!(
            total > usize::MAX as u128 && !admitted,
            "usize addition overflow"
        );
        assert_eq!(
            admitted,
            total <= maximum,
            "framing must enforce the byte limit"
        );
    }
}
