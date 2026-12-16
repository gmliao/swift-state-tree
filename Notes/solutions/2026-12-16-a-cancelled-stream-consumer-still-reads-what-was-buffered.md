---
title: "A cancelled stream consumer still reads what was buffered: the cancel decides only where the consumer checks it"
module: SwiftStateTreeTransport
date: 2026-12-16
problem_type: bug_class
component: outbound-send-path
symptoms:
  - "a frame queued before an at-once close goes out after the close"
  - "a close test fails now and then in a serial suite run, and passes alone"
  - "the drain reaches a close marker after the session was closed and cancelled"
root_cause: cancelled_async_stream_consumer_drains_its_buffer
resolution_type: code_fix
severity: medium
tags:
  - ordering
  - close
  - cancellation
  - async-stream
  - send
related:
  - "#1603"
  - "#911"
  - "2026-11-18-a-server-close-goes-around-the-send-queue"
---

# A cancelled stream consumer still reads what was buffered: the cancel decides only where the consumer checks it

## Problem

`SupersedeCloseOrderTests.landFailurePreemptsAPendingFinalFrame` failed now and then (2 runs in 8 on main, and 2 in 8 before the change it was first seen with): the error that the land failure's at-once 4016 close should have dropped went out after the close.

## Root cause

The at-once close (`WebSocketTransport.closeSession` → `handleDisconnection`) runs `continuation.finish()` and `drainTask.cancel()`. Neither empties the session stream:

- `AsyncStream` hands out buffered elements after `finish`. Its cancellation handler only ends a `next()` that is suspended, and a `next()` with an element in the buffer returns it.
- The drain didn't check its own cancellation, so it read the buffered error, sent it, then reached the ordered close's marker and ran its close.

So the outcome depended on whether the adapter's writer Task had already put the error into the stream when the close ran: a Task order, not one step's decision.

## Fix

The drain checks `Task.isCancelled` before it handles each element and ends if it is set. The cancel, made in the close's segment, now decides. A send already with the connection when the cancel lands still completes; nothing after it goes out, and no close marker behind it runs.

## Prevention

- `finish()` plus `cancel()` on a stream's consumer doesn't drop what is buffered. When a cancel must cut a queue, the consumer checks `Task.isCancelled` at the top of each element, and the code that cancels is the one that decides.
- Test it by forcing the order that leaks, not by load: hold the consumer inside an element (a held send), let the producer put the next elements into the buffer (wait for the producer to be idle), then cancel, release, and wait for the consumer's end (`drainEndForTesting`). A wait on the producer alone doesn't show what the consumer did.
