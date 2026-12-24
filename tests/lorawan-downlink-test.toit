// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a BSD0-style license that can be
// found in the tests/LICENSE file.

import crypto.aes as aes
import expect show *
import io

import lora
import lora.lorawan.crypto_ as crypto
import lora.lorawan.device
import lora.lorawan.end-device as end-device-service
import lora.lorawan.frames
import lora.lorawan.providers.end-device as provider
import lora.lorawan.region

KEY ::= #[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
ADDRESS ::= 0x2601_1bda

main:
  confirmed-downlink-test
  repeated-downlink-test
  failed-transmission-test
  service-acknowledges-once-test
  foreign-frames-test
  join-test
  service-keeps-receive-parameters-test

/// Confirmed downlinks are acknowledged once, with the next uplink.
confirmed-downlink-test:
  radio := FakeRadio
  endpoint := create-endpoint radio
  radio.responses = [build-downlink "on" --counter=0 --confirmed]
  downlink := endpoint.send "a"
  expect-equals "on" downlink.payload.to-string
  expect-not (is-acknowledgement radio.transmitted[0])
  expect-null (endpoint.send "b")
  expect (is-acknowledgement radio.transmitted[1])
  expect-null (endpoint.send "c")
  expect-not (is-acknowledgement radio.transmitted[2])

  radio.responses = [build-downlink "off" --counter=1 --confirmed=false]
  expect-equals "off" (endpoint.send "d").payload.to-string
  expect-null (endpoint.send "e")
  expect-not (is-acknowledgement radio.transmitted[4])

/// If the acknowledgement gets lost, then the network sends the same frame again.
repeated-downlink-test:
  radio := FakeRadio
  endpoint := create-endpoint radio
  frame := build-downlink "on" --counter=0 --confirmed
  radio.responses = [frame]
  expect-equals "on" (endpoint.send "a").payload.to-string
  radio.responses = [frame]
  expect-null (endpoint.send "b")
  expect (is-acknowledgement radio.transmitted[1])
  expect-null (endpoint.send "c")
  expect (is-acknowledgement radio.transmitted[2])
  expect-null (endpoint.send "d")
  expect-not (is-acknowledgement radio.transmitted[3])

/// The acknowledgement isn't lost if the uplink can't be sent.
failed-transmission-test:
  radio := FakeRadio
  endpoint := create-endpoint radio
  radio.responses = [build-downlink "on" --counter=0 --confirmed]
  endpoint.send "a"
  radio.is-broken = true
  expect-throw "BROKEN": endpoint.send "b"
  radio.is-broken = false
  endpoint.send "c"
  expect (is-acknowledgement radio.transmitted.last)

/// A device that is opened for each uplink acknowledges a downlink only once.
service-acknowledges-once-test:
  radio := FakeRadio
  store := provider.MemoryStateStore
      --session=device.Session
          --device-address=ADDRESS
          --network-session-key=KEY
          --application-session-key=KEY
          --receive-delay-ms=1
  installed := provider.install
      --open=:: device.ClassA --radio=radio --region=region.Eu868 --receive-window-ms=1
      --close=:: null
      --state-store=store
      --credentials=(provider.OtaaCredentials
          --application-key=KEY
          --join-eui=(ByteArray 8)
          --device-eui=(ByteArray 8))
  frame := build-downlink "on" --counter=0 --confirmed
  // The network repeats the downlink once.
  [[frame], [frame], [], []].do: | responses/List |
    radio.responses = responses
    client := end-device-service.v1
    client.send "a"
    client.close
    // The device is closed in the background.
    sleep --ms=50
  installed.uninstall
  expect-equals [false, true, true, false]
      radio.transmitted.map: is-acknowledgement it

/// Frames of other devices and repeated frames are ignored.
foreign-frames-test:
  valid := build-downlink "ok" --counter=0 --confirmed=false
  wrong-mic := valid.copy
  wrong-mic[wrong-mic.size - 1] ^= 1
  [
    #[],
    #[1, 2, 3],
    wrong-mic,
    build-downlink "x" --address=(ADDRESS + 1) --counter=0 --confirmed=false,
  ].do: | invalid/ByteArray |
    radio := FakeRadio
    endpoint := create-endpoint radio
    // The first window has the invalid frame, the second one the valid one.
    radio.responses = [invalid, valid]
    expect-equals "ok" (endpoint.send "a").payload.to-string
    // The same frame again.
    radio.responses = [valid, invalid]
    expect-null (endpoint.send "b")

join-test:
  radio := FakeRadio
  endpoint := device.ClassA --radio=radio --region=region.Eu868 --receive-window-ms=1
  accept := build-join-accept
  wrong := accept.copy
  wrong[5] ^= 1
  radio.responses = [wrong, accept]
  session := join endpoint
  expect-equals ADDRESS session.device-address
  expect-equals 1 session.rx1-offset
  expect-equals 3 session.rx2-data-rate
  expect-equals 5_000 session.receive-delay-ms
  expect-equals 5_000 endpoint.receive-delay-ms

  radio.responses = [wrong]
  expect-null (join endpoint)

join endpoint/device.ClassA -> device.Session?:
  return endpoint.join
      --application-key=KEY
      --join-eui=(ByteArray 8)
      --device-eui=(ByteArray 8)
      --device-nonce=1

/// The receive parameters are still used after the device was closed.
service-keeps-receive-parameters-test:
  endpoints := []
  radio := FakeRadio
  installed := provider.install
      --open=::
        endpoint := device.ClassA --radio=radio --region=region.Eu868 --receive-window-ms=1
        endpoints.add endpoint
        endpoint
      --close=:: null
      --state-store=provider.MemoryStateStore
      --credentials=(provider.OtaaCredentials
          --application-key=KEY
          --join-eui=(ByteArray 8)
          --device-eui=(ByteArray 8))
  client := end-device-service.v1
  radio.responses = [build-join-accept]
  expect client.join
  client.close

  client = end-device-service.v1
  expect client.activated
  client.close
  installed.uninstall
  expect-equals 2 endpoints.size
  endpoints.do: | endpoint/device.ClassA |
    expect-equals 1 endpoint.rx1-offset
    expect-equals 3 endpoint.rx2-data-rate
    expect-equals 5_000 endpoint.receive-delay-ms

create-endpoint radio/lora.Radio -> device.ClassA:
  return device.ClassA
      --radio=radio
      --region=region.Eu868
      --receive-delay-ms=1
      --receive-window-ms=1
      --session=device.Session
          --device-address=ADDRESS
          --network-session-key=KEY
          --application-session-key=KEY

is-acknowledgement uplink/ByteArray -> bool:
  return uplink[5] & 0x20 != 0

build-downlink payload/string --address/int=ADDRESS --counter/int --confirmed/bool -> ByteArray:
  message := (ByteArray 9) + (crypto.crypt-payload KEY payload.to-byte-array
      --direction=crypto.DOWNLINK
      --device-address=address
      --frame-counter=counter)
  message[0] = confirmed ? frames.CONFIRMED-DOWN : frames.UNCONFIRMED-DOWN
  io.LITTLE-ENDIAN.put-uint32 message 1 address
  io.LITTLE-ENDIAN.put-uint16 message 6 counter
  message[8] = 1
  mic := crypto.data-mic KEY message
      --direction=crypto.DOWNLINK
      --device-address=address
      --frame-counter=counter
  return message + mic

/// Uses an RX1 offset of 1, data rate 3 for RX2, and a delay of 5 seconds.
build-join-accept -> ByteArray:
  content := ByteArray 12
  io.LITTLE-ENDIAN.put-uint32 content 6 ADDRESS
  content[10] = 0x13
  content[11] = 5
  mic := crypto.join-mic KEY #[0x20] + content
  cipher := aes.AesEcb.decryptor KEY
  try:
    return #[0x20] + (cipher.decrypt content + mic)
  finally:
    cipher.close

/// Every call to $receive returns the next response.
class FakeRadio implements lora.Radio:
  transmitted/List := []
  responses/List := []
  is-broken/bool := false

  configure configuration/lora.Configuration -> none:

  transmit payload/io.Data -> none:
    if is-broken: throw "BROKEN"
    transmitted.add payload

  receive --header-timeout-ms/int?=null -> lora.Packet?:
    if responses.is-empty: return null
    response := responses.first
    responses = responses[1..]
    return lora.Packet response -80.0 5.0

  standby -> none:
  sleep -> none:
  close -> none:
