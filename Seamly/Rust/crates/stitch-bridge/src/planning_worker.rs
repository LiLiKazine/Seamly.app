use crate::BridgePlanningError;
use futures_channel::oneshot;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::sync::{OnceLock, mpsc};
use std::thread;

type Job = Box<dyn FnOnce() + Send>;

// One FIFO worker per process bounds simultaneous full-resolution image sets.
static QUEUE: OnceLock<Result<mpsc::Sender<Job>, std::io::Error>> = OnceLock::new();

pub(super) async fn run<T: Send + 'static>(
    cancelled: Arc<AtomicBool>,
    compute: impl FnOnce() -> Result<T, BridgePlanningError> + Send + 'static,
) -> Result<T, BridgePlanningError> {
    if cancelled.load(Ordering::Acquire) {
        return Err(BridgePlanningError::Cancelled);
    }
    let queue = QUEUE
        .get_or_init(|| {
            let (sender, receiver) = mpsc::channel::<Job>();
            thread::Builder::new()
                .name("photo-planning".into())
                .spawn(move || {
                    for job in receiver {
                        // A panicking job drops its response channel. Keep the worker available for retries.
                        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(job));
                    }
                })?;
            Ok(sender)
        })
        .as_ref()
        .map_err(|_| BridgePlanningError::Unexpected)?;
    let (reply, result) = oneshot::channel();
    queue
        .send(Box::new(move || {
            if reply.is_canceled() {
                return;
            }
            let result = if cancelled.load(Ordering::Acquire) {
                Err(BridgePlanningError::Cancelled)
            } else {
                let value = compute();
                if cancelled.load(Ordering::Acquire) {
                    Err(BridgePlanningError::Cancelled)
                } else {
                    value
                }
            };
            let _ = reply.send(result);
        }))
        .map_err(|_| BridgePlanningError::Unexpected)?;
    result.await.map_err(|_| BridgePlanningError::Unexpected)?
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::PhotoPlanRequest;
    use std::thread;

    #[test]
    fn computation_runs_off_the_polling_thread() {
        let polling_thread = thread::current().id();
        let worker_thread =
            futures_executor::block_on(run(PhotoPlanRequest::new().cancelled, || {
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
        let active_request = PhotoPlanRequest::new();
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
        let queued_request = PhotoPlanRequest::new();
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
