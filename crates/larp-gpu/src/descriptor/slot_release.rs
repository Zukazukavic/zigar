//! Detach dynamic-slot holds before returning slots to the allocator.
//! The caller holds the same allocator mutex used when taking slots.
use std::sync::Mutex;

pub(super) fn detach<T>(taken: &mut [bool], kept: &[Mutex<Option<T>>], first: usize) -> (u32, Vec<T>) {
    let mut given = 0;
    let mut retired = Vec::new();
    for (offset, occupied) in taken.iter_mut().enumerate() {
        if !*occupied {
            continue;
        }
        if let Some(slot) = kept.get(first + offset) {
            if let Some(old) = slot.lock().unwrap_or_else(|e| e.into_inner()).take() {
                retired.push(old);
            }
        }
        *occupied = false;
        given += 1;
    }
    (given, retired)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, mpsc};

    #[test]
    fn detaches_only_allocated_slots() {
        let mut taken = [true, false, true];
        let kept = [Mutex::new(Some(10)), Mutex::new(Some(20)), Mutex::new(None)];
        let (given, old) = detach(&mut taken, &kept, 0);
        assert_eq!(given, 2);
        assert_eq!(old, vec![10]);
        assert_eq!(taken, [false; 3]);
        assert_eq!(*kept[1].lock().unwrap(), Some(20));
    }

    #[test]
    fn allocator_cannot_reissue_slot_until_old_hold_is_detached() {
        struct Table {
            taken: Mutex<Vec<bool>>,
            kept: [Mutex<Option<u32>>; 1],
        }
        let table = Arc::new(Table { taken: Mutex::new(vec![true]), kept: [Mutex::new(Some(1))] });
        let mut release = table.taken.lock().unwrap();
        let (started_tx, started_rx) = mpsc::channel();
        let other = table.clone();
        let thread = std::thread::spawn(move || {
            started_tx.send(()).unwrap();
            let mut taken = other.taken.lock().unwrap();
            assert!(!taken[0]);
            taken[0] = true;
            *other.kept[0].lock().unwrap() = Some(2);
        });
        started_rx.recv().unwrap();
        let (given, old) = detach(&mut release, &table.kept, 0);
        assert_eq!((given, old), (1, vec![1]));
        drop(release);
        thread.join().unwrap();
        assert_eq!(*table.kept[0].lock().unwrap(), Some(2));
        assert!(table.taken.lock().unwrap()[0]);
    }
}
