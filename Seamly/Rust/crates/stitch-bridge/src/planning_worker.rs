use crate::BridgePlanningError;
use crate::worker::Worker;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

// One FIFO worker per process bounds simultaneous full-resolution image sets.
pub(crate) static WORKER: Worker = Worker::new("photo-planning");

pub(super) async fn run<T: Send + 'static>(
    cancelled: Arc<AtomicBool>,
    compute: impl FnOnce() -> Result<T, BridgePlanningError> + Send + 'static,
) -> Result<T, BridgePlanningError> {
    if cancelled.load(Ordering::Acquire) {
        return Err(BridgePlanningError::Cancelled);
    }
    WORKER
        .run(move || {
            if cancelled.load(Ordering::Acquire) {
                return Err(BridgePlanningError::Cancelled);
            }
            let value = compute();
            // A plan has no side effects, so a caller that left gets Cancelled, not the plan.
            if cancelled.load(Ordering::Acquire) {
                Err(BridgePlanningError::Cancelled)
            } else {
                value
            }
        })
        .await
        .map_err(|_| BridgePlanningError::Unexpected)?
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::SourcePlanRequest;
    use std::sync::mpsc;
    use std::thread;

    #[test]
    fn computation_runs_off_the_polling_thread() {
        let polling_thread = thread::current().id();
        let worker_thread =
            futures_executor::block_on(run(SourcePlanRequest::new().cancelled, || {
                Ok(thread::current().id())
            }))
            .unwrap();
        assert_ne!(worker_thread, polling_thread);
    }
    #[test]
    fn cancellation_skips_queued_work_and_allows_active_work_to_finish() {
        use std::future::Future;
        use std::sync::{
            Arc,
            atomic::{AtomicBool, Ordering},
        };
        use std::task::{Context, Waker};

        let (started, wait_started) = mpsc::channel();
        let (release, wait_release) = mpsc::channel();
        let active_finished = Arc::new(AtomicBool::new(false));
        let finished = active_finished.clone();
        let active_request = SourcePlanRequest::new();
        let mut active = Box::pin(run(active_request.cancelled.clone(), move || {
            started.send(()).unwrap();
            wait_release.recv().unwrap();
            finished.store(true, Ordering::SeqCst);
            Ok(())
        }));
        let mut context = Context::from_waker(Waker::noop());
        assert!(active.as_mut().poll(&mut context).is_pending());
        wait_started.recv().unwrap();
        let queued_started = Arc::new(AtomicBool::new(false));
        let started = queued_started.clone();
        let queued_request = SourcePlanRequest::new();
        let mut queued = Box::pin(run(queued_request.cancelled.clone(), move || {
            started.store(true, Ordering::SeqCst);
            Ok(())
        }));
        assert!(queued.as_mut().poll(&mut context).is_pending());
        queued_request.cancellation().cancel();
        active_request.cancellation().cancel();
        release.send(()).unwrap();
        assert_eq!(
            futures_executor::block_on(queued),
            Err(BridgePlanningError::Cancelled)
        );
        assert_eq!(
            futures_executor::block_on(active),
            Err(BridgePlanningError::Cancelled)
        );
        assert!(active_finished.load(Ordering::SeqCst));
        assert!(!queued_started.load(Ordering::SeqCst));
    }
}
