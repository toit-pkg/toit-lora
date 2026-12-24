// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a BSD0-style license that can be
// found in the tests/LICENSE file.

import expect show *
import lora
import lora.sx127x
import spi

main:
  corrupt-packet-test
  lost-packet-test
  transmit-timeout-test
  invert-iq-test

VALID-HEADER ::= 0x10
RX-DONE ::= 0x40
CRC-ERROR ::= 0x20

/// A corrupt packet doesn't end the wait for a packet.
corrupt-packet-test:
  chip := FakeSx127x
  radio := sx127x.Sx127x chip
  chip.packets = [
    [0, VALID-HEADER, #[]],
    [0, RX-DONE | CRC-ERROR, #[1, 2]],
    // Later than the longest packet would take.
    [600, VALID-HEADER, #[]],
    [0, RX-DONE, #[1, 2, 3]],
  ]
  packet := with-timeout --ms=3_000: radio.receive
  expect-equals #[1, 2, 3] packet.payload

  // The timeout for the header still applies.
  chip.packets = [
    [0, VALID-HEADER, #[]],
    [0, RX-DONE | CRC-ERROR, #[1, 2]],
  ]
  expect-null (radio.receive --header-timeout-ms=50)

/// A packet that ends after the header doesn't end the wait, either.
lost-packet-test:
  chip := FakeSx127x
  radio := sx127x.Sx127x chip
  chip.packets = [
    [0, VALID-HEADER, #[]],
    [600, VALID-HEADER, #[]],
    [0, RX-DONE, #[1, 2, 3]],
  ]
  packet := with-timeout --ms=3_000: radio.receive
  expect-equals #[1, 2, 3] packet.payload

/// The driver doesn't wait forever for a radio that doesn't work anymore.
transmit-timeout-test:
  chip := FakeSx127x
  radio := sx127x.Sx127x chip
  radio.transmit #[1]
  chip.is-stuck = true
  expect-throw "LORA_TX_TIMEOUT": radio.transmit #[2]
  chip.is-stuck = false
  radio.transmit #[3]
  // The deadline of the caller has priority.
  chip.is-stuck = true
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=100: radio.transmit #[4]

/// The polarity is inverted for receiving (bit 6) and for sending (bit 0).
invert-iq-test:
  chip := FakeSx127x
  radio := sx127x.Sx127x chip
  expect-equals 0x01 chip.registers[0x33] & 0x41
  radio.configure (lora.Configuration --invert-iq)
  expect-equals 0x40 chip.registers[0x33] & 0x41

class FakeSx127x extends spi.DeviceBase_:
  registers/ByteArray := ByteArray 0x80
  /// Whether the radio never finishes a transmission.
  is-stuck/bool := false
  /// Lists of a delay in milliseconds after the previous entry, the interrupt flags, and the payload.
  packets/List := []
  fifo_/ByteArray := #[]
  last-us_/int := Time.monotonic-us

  constructor:
    registers[0x42] = 0x12  // The version.

  transfer -> none
      data/ByteArray
      --from/int=0
      --to/int=data.size
      --read/bool=false
      --dc/int=0
      --command/int=0
      --address/int=0
      --keep-cs-active/bool=false:
    register := data[0] & 0x7f
    if data[0] & 0x80 != 0:
      write_ register data[1..]
      return
    if register == 0x00:
      data.replace 1 fifo_
      return
    if register == 0x12 and registers[0x01] & 7 == 5: receive_
    data[1] = registers[register]

  write_ register/int bytes/ByteArray -> none:
    if register == 0x00: return
    if register == 0x12:
      // Writing the flags clears them.
      registers[0x12] &= ~bytes[0]
      return
    registers.replace register bytes
    if register == 0x01 and bytes[0] & 7 == 3 and not is-stuck:
      registers[0x12] |= 0x08  // Transmission done.

  receive_ -> none:
    if registers[0x12] != 0 or packets.is-empty: return
    packet := packets.first
    if Time.monotonic-us < last-us_ + packet[0] * 1_000: return
    packets = packets[1..]
    last-us_ = Time.monotonic-us
    registers[0x12] = packet[1]
    fifo_ = packet[2]
    registers[0x13] = fifo_.size

  with-reserved-bus [block]: block.call

  close -> none:
