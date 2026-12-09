use super::{collect_ready, Waiting, FRAMES, LIMIT};
use std::collections::VecDeque;

#[test]
fn queue_over_limit_never_returns_unready_slots() {
    let mut q: VecDeque<Waiting> = (0..=LIMIT as u64)
        .map(|slot| Waiting { slot, frame: 10, stamp: 0 })
        .collect();
    let (ready, _) = collect_ready(&mut q, 10 + FRAMES - 1, 100, 100);
    assert!(ready.is_empty());
    assert_eq!(q.len(), LIMIT + 1);
    let (ready, _) = collect_ready(&mut q, 10 + FRAMES, 101, 100);
    assert!(ready.is_empty());
    assert_eq!(q.len(), LIMIT + 1);
    let (ready, waited) = collect_ready(&mut q, 10 + FRAMES, 101, 101);
    assert_eq!(ready.len(), LIMIT + 1);
    assert_eq!(ready[0], 0);
    assert_eq!(ready[LIMIT], LIMIT as u64);
    assert_eq!(waited, (LIMIT as u64 + 1) * FRAMES);
    assert!(q.is_empty());
}

#[test]
fn mixed_retirement_stamps_wait_for_their_own_completion() {
    let mut q = VecDeque::from([
        Waiting { slot: 1, frame: 1, stamp: 5 },
        Waiting { slot: 2, frame: 2, stamp: 8 },
        Waiting { slot: 3, frame: 9, stamp: 0 },
    ]);
    let (ready, _) = collect_ready(&mut q, 10, 10, 5);
    assert_eq!(ready, vec![1]);
    assert_eq!(q.len(), 2);
    let (ready, _) = collect_ready(&mut q, 12, 10, 8);
    assert_eq!(ready, vec![2]);
    assert_eq!(q.len(), 1);
    let (ready, _) = collect_ready(&mut q, 12, 10, 10);
    assert_eq!(ready, vec![3]);
}
