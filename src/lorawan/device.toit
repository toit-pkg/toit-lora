// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io

import ..radio as lora
import .frames as frames
import .region as region

JOIN-ACCEPT-DELAY-MS ::= 5_000

/** Mutable LoRaWAN 1.0.x activation and frame-counter state. */
class Session:
  device-address/int
  network-session-key/ByteArray
  application-session-key/ByteArray
  uplink-counter/int := ?
  downlink-counter/int := ?

  /**
  The receive parameters that the network has chosen when the device joined.
  Null, if they aren't known.
  */
  rx1-offset/int?
  rx2-data-rate/int?
  receive-delay-ms/int?

  /** Whether the next uplink must acknowledge a confirmed downlink. */
  acknowledge-downlink/bool := ?

  constructor
      --.device-address/int
      --.network-session-key/ByteArray
      --.application-session-key/ByteArray
      --.uplink-counter/int=0
      --.downlink-counter/int=0
      --.rx1-offset/int?=null
      --.rx2-data-rate/int?=null
      --.receive-delay-ms/int?=null
      --.acknowledge-downlink/bool=false:

/**
Blocking LoRaWAN 1.0.x Class A end device.

The class implements ABP uplinks and OTAA joins with RX1 and RX2 windows. The
  caller is responsible for persisting session keys and both frame counters.
*/
class ClassA:
  radio_/lora.Radio
  region_/region.Region
  session_/Session? := null
  data-rate/int
  tx-power/int
  rx1-offset/int := ?
  rx2-data-rate/int? := ?
  receive-delay-ms/int := ?
  receive-window-ms/int

  constructor
      --radio/lora.Radio
      --region/region.Region
      --session/Session?=null
      --.data-rate/int=0
      --.tx-power/int=14
      --.rx1-offset/int=0
      --.rx2-data-rate/int?=null
      --.receive-delay-ms/int=1_000
      --.receive-window-ms/int=1_000:
    radio_ = radio
    region_ = region
    if session: this.session = session

  /** The current session, or null if the device isn't activated. */
  session -> Session?: return session_

  /**
  Sets the current session.
  If the session contains receive parameters, then they replace the ones of this
    device.
  */
  session= value/Session? -> none:
    session_ = value
    if not value: return
    if value.rx1-offset: rx1-offset = value.rx1-offset
    if value.rx2-data-rate: rx2-data-rate = value.rx2-data-rate
    if value.receive-delay-ms: receive-delay-ms = value.receive-delay-ms

  /**
  Sends one Class A uplink and returns a valid downlink received in RX1 or RX2.
  */
  send -> frames.Downlink?
      payload/io.Data
      --port/int=1
      --confirmed/bool=false
      --adr/bool=false:
    return send payload
        --port=port
        --confirmed=confirmed
        --adr=adr
        --on-counter-reserved=:

  /**
  Sends one Class A uplink and invokes $on-counter-reserved after reserving its
    frame counter and before touching the radio.

  Calls $on-counter-reserved after incrementing the uplink counter and before
    touching the radio. Persistent providers use this hook to make counter
    reuse impossible after a reset.
  */
  send -> frames.Downlink?
      payload/io.Data
      --port/int=1
      --confirmed/bool=false
      --adr/bool=false
      [--on-counter-reserved]:
    if not session: throw "LORAWAN_NOT_ACTIVATED"
    bytes := ByteArray payload.byte-size
    payload.write-to-byte-array bytes --at=0 0 payload.byte-size
    counter := session.uplink-counter
    uplink := region_.uplink --frame-counter=counter --data-rate=data-rate
    if bytes.size > uplink.max-payload-size: throw "LORAWAN_PAYLOAD_TOO_LARGE"
    frame := frames.build-uplink bytes
        --network-session-key=session.network-session-key
        --application-session-key=session.application-session-key
        --device-address=session.device-address
        --frame-counter=counter
        --port=port
        --confirmed=confirmed
        --adr=adr
        --acknowledgement=session.acknowledge-downlink
    acknowledges := session.acknowledge-downlink
    session.uplink-counter++
    // Cleared before the session is saved.  Otherwise a device that is opened
    // again would acknowledge downlinks that it never received.
    session.acknowledge-downlink = false
    is-transmitted := false
    try:
      on-counter-reserved.call
      configure_ uplink
      radio_.transmit frame
      is-transmitted = true
    finally:
      if acknowledges and not is-transmitted: session.acknowledge-downlink = true
    transmitted-at := Time.monotonic-us
    return receive-data-windows_ uplink transmitted-at

  /**
  Performs one OTAA join exchange and installs the resulting session.

  The caller must persist $device-nonce and increment it before every call.
    Reusing a nonce with the same $join-eui causes compliant Join Servers to
    reject the Join-Request.
  */
  join -> Session?
      --application-key/ByteArray
      --join-eui/ByteArray
      --device-eui/ByteArray
      --device-nonce/int:
    request := frames.build-join-request
        --application-key=application-key
        --join-eui=join-eui
        --device-eui=device-eui
        --device-nonce=device-nonce
    uplink := region_.uplink --frame-counter=device-nonce --data-rate=data-rate
    configure_ uplink
    radio_.transmit request
    transmitted-at := Time.monotonic-us
    accepted/frames.JoinAccept? := receive-windows_ uplink transmitted-at JOIN-ACCEPT-DELAY-MS: | frame/ByteArray |
      frames.parse-join-accept frame
          --application-key=application-key
          --device-nonce=device-nonce
    if not accepted: return null
    session = Session
        --device-address=accepted.device-address
        --network-session-key=accepted.network-session-key
        --application-session-key=accepted.application-session-key
        --rx1-offset=accepted.rx1-offset
        --rx2-data-rate=accepted.rx2-data-rate
        --receive-delay-ms=accepted.receive-delay-seconds * 1_000
    return session

  receive-data-windows_ -> frames.Downlink?
      uplink/region.RadioParameters
      transmitted-at/int:
    downlink/frames.Downlink? := receive-windows_ uplink transmitted-at receive-delay-ms: | frame/ByteArray |
      if is-last-downlink_ frame:
        // The network didn't get the acknowledgement.  Acknowledge the downlink
        // again, but don't return it a second time.
        repeated := parse-downlink_ frame --counter=(session.downlink-counter - 1)
        if repeated.confirmed: session.acknowledge-downlink = true
        null
      else:
        parse-downlink_ frame
            --counter=(reconstruct-counter_ session.downlink-counter frame)
    if not downlink: return null
    session.downlink-counter = downlink.frame-counter + 1
    if downlink.confirmed: session.acknowledge-downlink = true
    return downlink

  parse-downlink_ frame/ByteArray --counter/int -> frames.Downlink:
    return frames.parse-downlink frame
        --network-session-key=session.network-session-key
        --application-session-key=session.application-session-key
        --device-address=session.device-address
        --frame-counter=counter

  /// Whether the $frame has the counter of the last downlink.
  is-last-downlink_ frame/ByteArray -> bool:
    if session.downlink-counter == 0 or frame.size < 8: return false
    return (frame[6] | (frame[7] << 8)) == (session.downlink-counter - 1) & 0xffff

  /**
  Listens in both receive windows.
  Calls $parse with the received frame, and returns its result. If the frame isn't
    valid or is for another device, then the second window is used as well.
  */
  receive-windows_ -> any
      uplink/region.RadioParameters
      transmitted-at/int
      delay-ms/int
      [parse]:
    first := region_.rx1
        --uplink-channel=uplink.channel
        --data-rate=data-rate
        --offset=rx1-offset
    configure_ first --receive
    wait-until_ transmitted-at + delay-ms * 1_000
    result := receive-window_ parse
    if result: return result
    second := region_.rx2 --data-rate=rx2-data-rate
    configure_ second --receive
    wait-until_ transmitted-at + (delay-ms + 1_000) * 1_000
    return receive-window_ parse

  configure_ -> none
      parameters/region.RadioParameters
      --receive/bool=false:
    configuration := lora.Configuration
        --frequency=parameters.frequency
        --bandwidth=parameters.bandwidth
        --spreading-factor=parameters.spreading-factor
        --coding-rate=5
        --preamble-length=8
        --crc=not receive
        --invert-iq=receive
        --sync-word=lora.PUBLIC-SYNC-WORD
        --tx-power=tx-power
    radio_.configure configuration

  receive-window_ [parse] -> any:
    packet := radio_.receive --header-timeout-ms=receive-window-ms
    if not packet: return null
    // Other devices use the same channels, so anything can arrive here.
    catch --unwind=(: it is not string or not it.starts-with "LORAWAN_"):
      return parse.call packet.payload
    return null

  static reconstruct-counter_ -> int
      expected/int
      frame/ByteArray:
    if frame.size < 8: throw "LORAWAN_DOWNLINK_TOO_SHORT"
    low := frame[6] | (frame[7] << 8)
    candidate := (expected & 0xffff_0000) | low
    if candidate < expected: candidate += 0x1_0000
    return candidate

  static wait-until_ -> none
      deadline/int:
    remaining := deadline - Time.monotonic-us
    if remaining > 0: sleep (Duration --us=remaining)
