//! `CARRepository::visit_records_with_limits` against `CARRepository::parse_with_limits`.

mod common;

use petrel_repo::car::{CARRecordVisit, CARRepository};
use petrel_repo::error::CARReaderError;
use petrel_repo::limits::RepositoryLimits;

#[cfg_attr(not(target_arch = "wasm32"), test)]
fn visitor_matches_retained_parse_on_real_repository() {
    let car = common::real_repo_car();
    let repo = common::parse_repo_differential(car, &RepositoryLimits::network_scale()).unwrap();
    assert!(!repo.records.is_empty());
}

/// Every single-byte corruption and every truncation point at a fixed stride
/// gives the same result through both entry points.
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn visitor_matches_retained_parse_on_corrupted_and_truncated_archives() {
    let car = common::real_repo_car();
    let limits = RepositoryLimits::network_scale();
    let stride = (car.len() / 127).max(1);
    let mut errors = 0_usize;
    for offset in (0..car.len()).step_by(stride) {
        let mut flipped = car.to_vec();
        flipped[offset] ^= 0x5a;
        if common::parse_repo_differential(&flipped, &limits).is_err() {
            errors += 1;
        }
        if common::parse_repo_differential(&car[..offset], &limits).is_err() {
            errors += 1;
        }
    }
    // Positive control: the sweep actually exercised error paths.
    assert!(errors > 120, "only {errors} corrupted inputs were rejected");
}

/// Tight limits fail at the same point through both entry points.
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn visitor_matches_retained_parse_under_tight_limits() {
    let car = common::real_repo_car();
    let full = CARRepository::parse(car).unwrap();
    let record_count = full.records.len();

    let mut records = RepositoryLimits::network_scale();
    records.max_record_count = record_count / 2;
    assert!(matches!(
        common::parse_repo_differential(car, &records),
        Err(CARReaderError::Limit(_))
    ));

    let mut nodes = RepositoryLimits::network_scale();
    nodes.max_mst_node_count = 2;
    assert!(matches!(
        common::parse_repo_differential(car, &nodes),
        Err(CARReaderError::Limit(_))
    ));

    let mut depth = RepositoryLimits::network_scale();
    depth.max_mst_depth = 1;
    assert_eq!(
        common::parse_repo_differential(car, &depth).unwrap_err(),
        CARReaderError::MstDepthLimitExceeded
    );
}

#[derive(Debug, PartialEq, Eq)]
enum StopError {
    Car(CARReaderError),
    Stop,
}

impl From<CARReaderError> for StopError {
    fn from(err: CARReaderError) -> Self {
        Self::Car(err)
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
fn visitor_error_stops_the_walk() {
    let car = common::real_repo_car();
    let mut seen = 0_usize;
    let result = CARRepository::visit_records(car, |_: CARRecordVisit<'_>| {
        seen += 1;
        if seen == 3 {
            Err(StopError::Stop)
        } else {
            Ok(())
        }
    });
    assert_eq!(result.unwrap_err(), StopError::Stop);
    assert_eq!(seen, 3);

    let mut flipped = car.to_vec();
    let last = flipped.len() - 1;
    flipped[last] ^= 0x5a;
    let result =
        CARRepository::visit_records(&flipped, |_: CARRecordVisit<'_>| Ok::<(), StopError>(()));
    assert!(matches!(result, Err(StopError::Car(_))));
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
fn visitor_record_bytes_borrow_from_the_archive() {
    let car = common::real_repo_car();
    let range = car.as_ptr_range();
    let mut borrowed = 0_usize;
    CARRepository::visit_records(car, |visit: CARRecordVisit<'_>| {
        if let Some(bytes) = visit.bytes {
            assert!(range.contains(&bytes.as_ptr()));
            assert!(visit.cid.matches_content(bytes));
            borrowed += 1;
        }
        Ok::<(), CARReaderError>(())
    })
    .unwrap();
    assert!(borrowed > 0);
}
