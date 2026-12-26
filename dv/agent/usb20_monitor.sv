class usb20_monitor extends dv_base_monitor #(.ITEM_T(usb_transaction),.CFG_T (usb20_agent_cfg));
  `uvm_component_utils(usb20_monitor)
  virtual usb20_if vif;
  // Variables used to undo NRZI and bit stuffing
  bit prev_dp;
  int ones_cnt;
  bit trans_from_device;
  bit check_packet_bitstuff;
  bit bitstuff_error;
  bit bitstuff_pending_eop;
  int unsigned stuffed_bits_cnt;

  // Min SE0 duration for a bus reset: 2.5 us per the USB spec (48 cycles = 1 us)
  localparam int unsigned CYCLES_PER_US   = 48;
  localparam int unsigned RESET_MIN_CYCLES = (5 * CYCLES_PER_US) / 2;

 // Resume signaling timing.
localparam int unsigned RESUME_MIN_CYCLES = 1000 * CYCLES_PER_US;
localparam int unsigned RESUME_SE0_CYCLES = 16 * 4;
localparam int unsigned RESUME_J_CYCLES   = 8 * 4;  

  function new(string name = "usb20_monitor", uvm_component parent = null);
    super.new(name, parent);
  endfunction
  virtual function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual usb20_if)::get(this, "", "vif", vif)) begin
      `uvm_fatal(`gfn, "Monitor could not get the virtual interface 'vif' from the config_db")
    end
  endfunction

  // Bus pins. In the tb each direction has its own wires: when the DUT is
  // sending (cio_usb_dp_en_o = 1) the line is on the _o pins, otherwise on _i (host).
  // All pin reads go through here.
  function bit dut_driving(); return (vif.cio_usb_dp_en_o == 1'b1); endfunction
  function bit dut_tx_dp();   return vif.usb_tx_use_d_se0_o ? (vif.usb_tx_d_o & ~vif.usb_tx_se0_o) : vif.cio_usb_dp_o; endfunction
  function bit dut_tx_dn();   return vif.usb_tx_use_d_se0_o ? (~vif.usb_tx_d_o & ~vif.usb_tx_se0_o) : vif.cio_usb_dn_o; endfunction
  function bit raw_dp();      return dut_driving() ? dut_tx_dp() : vif.cio_usb_dp_i; endfunction
  function bit raw_dn();      return dut_driving() ? dut_tx_dn() : vif.cio_usb_dn_i; endfunction
  function bit line_dp();     return cfg.pinflip ? raw_dn() : raw_dp(); endfunction
  function bit line_dn();     return cfg.pinflip ? raw_dp() : raw_dn(); endfunction

  // Line states
  function bit line_is_j();   return (line_dp() == 1'b1 && line_dn() == 1'b0); endfunction
  function bit line_is_k();   return (line_dp() == 1'b0 && line_dn() == 1'b1); endfunction
  function bit line_is_se0(); return (line_dp() == 1'b0 && line_dn() == 1'b0); endfunction

  // Calculate USB CRC16 using the reflected polynomial.
  // Return the complemented CRC in reflected representation.
  function automatic bit [15:0] calc_expected_crc16(byte data[]);
    bit [15:0] crc = 16'hFFFF;

    foreach (data[i]) begin
      for (int b = 0; b < 8; b++) begin
        if (crc[0] ^ data[i][b]) begin
          crc = (crc >> 1) ^ 16'hA001;
        end else begin
          crc = crc >> 1;
        end
      end
    end

    return ~crc;
  endfunction

  // Task called by the parent class dv_base_monitor
  virtual protected task collect_trans();
    usb_transaction trans;
    bit is_se0;
    bit valid;
    bit current_dir_in = 1'b0;
    bit [3:0] current_endp = 4'h0;

    forever begin
      if (cfg != null && !cfg.en_monitor) begin
        @(posedge vif.clk_i);
        continue;
      end

      // 1. Wait for the line to leave J: K = start of packet, SE0 = possible reset
      wait_for_start_of_packet(is_se0);

      if (cfg != null && !cfg.en_monitor) begin
        continue;
      end

      // 2. Create the item that stores the captured transaction
      trans = usb_transaction::type_id::create("trans");
      trans.from_device = dut_driving(); // who started sending

      // 3. Collect the reset or the packet
      if (is_se0) begin
        collect_bus_reset(trans, valid);
        current_dir_in = 1'b0;
        current_endp   = 4'h0;
      end else begin
        collect_packet(trans, valid);

        // Resume signaling is a bus event, not a USB packet.
  if (trans.kind == usb_transaction::USB_ITEM_RESUME) begin
    current_dir_in = 1'b0;
    current_endp   = 4'h0;
  end else if (trans.pid == usb_transaction::PID_IN) begin
          current_dir_in = 1'b1;
          current_endp   = trans.endp;
          trans.dir_in   = 1'b1;
        end else if (trans.pid inside {usb_transaction::PID_OUT, usb_transaction::PID_SETUP}) begin
          current_dir_in = 1'b0;
          current_endp   = trans.endp;
          trans.dir_in   = 1'b0;
        end else begin
          trans.dir_in   = current_dir_in;
          trans.endp     = current_endp;
        end
      end

      // 4. Only valid items are sent to the scoreboard
      if (valid) begin
        `uvm_info(`gfn, {"TRACE: Item captured by the monitor:\n", trans.sprint()}, UVM_LOW)
        analysis_port.write(trans);
      end
    end
  endtask

  // Helper task: waits for the line to leave J and reports whether it went to K or SE0
  task wait_for_start_of_packet(output bit is_se0);
    @(posedge vif.clk_i);
    // While the monitor is disabled or the line is idle (J or SE1)
    while ((cfg != null && !cfg.en_monitor) || (!line_is_k() && !line_is_se0())) begin
      if ((cfg == null || cfg.en_monitor) && !line_is_j()) begin
        `uvm_warning(`gfn, "Line in SE1 (D+=1, D-=1) while waiting for start of packet")
      end
      @(posedge vif.clk_i);
    end
    is_se0 = line_is_se0();
    `uvm_info(`gfn, is_se0 ? "TRACE: SE0 detected (possible bus reset)"
                           : "TRACE: K detected (start of packet)", UVM_HIGH)

    // Initialize the NRZI and bit stuffing variables
    prev_dp  = 1'b1; // the line was in J (D+=1)
    ones_cnt = 0;
  endtask

  // Measures how long the line stays in SE0. It is a bus reset only if it lasts >= 2.5 us;
  // a shorter SE0 is ignored.
  task collect_bus_reset(usb_transaction trans, output bit valid);
    int unsigned count_cycles = 0;

    // The line is already in SE0 (ensured by wait_for_start_of_packet): count until it leaves
    while (line_is_se0()) begin
      count_cycles++;
      @(posedge vif.clk_i);
    end

    valid = (count_cycles >= RESET_MIN_CYCLES);
    if (valid) begin
      trans.kind     = usb_transaction::USB_ITEM_BUS_RESET;
      trans.reset_us = count_cycles / CYCLES_PER_US;
    end else begin
      `uvm_warning(`gfn, $sformatf("SE0 of %0d cycles is too short for a bus reset, ignoring",
                                   count_cycles))
    end
  endtask

  // Reads the next bit. eop = 1 if the line was in SE0 (end of packet): in that case
  // out_bit is not valid and the NRZI/stuffing state is not updated.
  task get_next_bit(output bit out_bit, output bit eop);
    bit current_dp;

    // Report an EOP already detected while expecting a stuffed bit.
    if (bitstuff_pending_eop) begin
      bitstuff_pending_eop = 1'b0;
      out_bit = 1'b0;
      eop = 1'b1;
      return;
    end

    // 1. Wait until the middle of the bit time (2 cycles at 48 MHz) to sample reliably
    repeat (2) @(posedge vif.clk_i);
    eop = line_is_se0();
    if (eop) return;
    current_dp = line_dp();

    // 2. Undo NRZI
    if (current_dp == prev_dp) begin
      out_bit = 1'b1; // line did not change: the bit is '1'
      ones_cnt++;
    end else begin
      out_bit = 1'b0; // line toggled: the bit is '0'
      ones_cnt = 0;
    end

    prev_dp = current_dp; // keep it for the next bit

    // 3. Finish the second half of the bit time (2 more cycles)
    repeat (2) @(posedge vif.clk_i);

    // 4. Undo bit stuffing (unstuffing)
    if (ones_cnt == 6) begin
      // Sample the expected stuffed zero.
      repeat (2) @(posedge vif.clk_i);

      if (cfg.allow_bitstuff_err && !trans_from_device &&
          (line_is_se0() || line_dp() == prev_dp)) begin
        // Host intentionally bypassed bit stuffing (7th consecutive '1').
        bitstuff_error = 1'b1;
        ones_cnt = 0;
        if (line_is_se0()) begin
          bitstuff_pending_eop = 1'b1;
          return;
        end
        prev_dp = line_dp();
        repeat (2) @(posedge vif.clk_i);
        return;
      end

      if (check_packet_bitstuff) begin
        if (line_is_se0()) begin
          // EOP arrived before the mandatory stuffed zero.
          bitstuff_error = 1'b1;
          bitstuff_pending_eop = 1'b1;
          ones_cnt = 0;
          return;
        end

        if ((!line_is_j() && !line_is_k()) ||
            (line_dp() == prev_dp)) begin
          bitstuff_error = 1'b1;
        end else begin
          stuffed_bits_cnt++;
        end
      end

      prev_dp = line_dp();
      repeat (2) @(posedge vif.clk_i);
      ones_cnt = 0;
    end
  endtask

// Collect sustained K signaling followed by a Low Speed EOP.
task collect_resume_signaling(
  usb_transaction trans,
  output bit valid
);

  int unsigned k_cycles;
  int unsigned se0_cycles;
  bit idle_valid;

  // Eight clock cycles have already been consumed
  // while examining the first two SYNC bits.
  k_cycles = 8;
  se0_cycles = 0;
  idle_valid = 1'b1;
  valid = 1'b0;

  while (line_is_k()) begin
    k_cycles++;
    @(posedge vif.clk_i);
  end

  // Reject short or malformed signaling.
  if (k_cycles < RESUME_MIN_CYCLES - 1) begin
    `uvm_error(`gfn,
      $sformatf("Invalid Resume K duration: %0d cycles",
                k_cycles))
    return;
  end

  // Measure the SE0 portion of the Low Speed EOP.
  while (line_is_se0()) begin
    se0_cycles++;
    @(posedge vif.clk_i);
  end

  // Verify the return to J for one Low Speed bit.
  repeat (RESUME_J_CYCLES) begin
    if (!line_is_j())
      idle_valid = 1'b0;

    @(posedge vif.clk_i);
  end

  trans.kind = usb_transaction::USB_ITEM_RESUME;
  trans.resume_us = (k_cycles + CYCLES_PER_US / 2)
                    / CYCLES_PER_US;

  valid = (se0_cycles >= RESUME_SE0_CYCLES - 1) &&
          (se0_cycles <= RESUME_SE0_CYCLES + 1) &&
          idle_valid &&
          !trans.from_device;

  if (!valid) begin
    `uvm_error(`gfn,
      $sformatf(
        "Invalid Resume Signaling: SE0=%0d cycles J_valid=%0b",
        se0_cycles, idle_valid))
  end else begin
    `uvm_info(`gfn,
      $sformatf("Resume Signaling detected: %0d us",
                trans.resume_us),
      UVM_LOW)
  end

endtask

  task collect_packet(usb_transaction trans, output bit valid);
    bit [7:0]  sync_byte;
    bit [7:0]  pid_byte;
    bit [15:0] token_payload;
    bit        raw_bit;
    bit        eop;
    bit [7:0]  cur_byte;
    int        bit_cnt;
    byte       bytes[$];

    valid = 1'b1;

    // Initialize bit stuffing validation for the current packet.
    trans_from_device = trans.from_device;
    check_packet_bitstuff = cfg.check_dut_bitstuff && trans.from_device;
    bitstuff_error = 1'b0;
    bitstuff_pending_eop = 1'b0;
    stuffed_bits_cnt = 0;

    // 1. Read the SYNC byte or detect Resume Signaling.
for (int i = 0; i < 8; i++) begin
  get_next_bit(raw_bit, eop);
  sync_byte[i] = raw_bit;

  // A valid SYNC begins with alternating K and J.
  // Two initial K bits may indicate Resume Signaling.
  if (i == 1 &&
      sync_byte[0] == 1'b0 &&
      sync_byte[1] == 1'b1 &&
      line_is_k() &&
      !trans.from_device) begin

    collect_resume_signaling(trans, valid);
    return;

  end
end
    // SYNC: the bits on the wire are 0,0,0,0,0,0,0,1 and bit i goes to sync_byte[i] -> 8'h80
    if (sync_byte != 8'h80) begin
      `uvm_error(`gfn, $sformatf("Invalid SYNC: 0x%02h (expected 0x80)", sync_byte))
      valid = 1'b0;
    end

    // 2. Read the PID byte
    for (int i = 0; i < 8; i++) begin
      get_next_bit(raw_bit, eop);
      pid_byte[i] = raw_bit;
    end
    // PID: the upper 4 bits are the complement of the lower 4
    if (valid && pid_byte[7:4] != ~pid_byte[3:0]) begin
      if (cfg.allow_invalid_pid && !trans.from_device) begin
        `uvm_info(`gfn, $sformatf("Expected invalid PID from host: 0x%02h", pid_byte), UVM_LOW)
      end else begin
        `uvm_error(`gfn, $sformatf("Invalid PID: 0x%02h (check bits do not match)", pid_byte))
      end
      valid = 1'b0;
    end

    // 3. Read the payload based on the PID (only if SYNC and PID are valid)
    if (valid) begin
      // Use only the lower 4 PID bits (the other 4 are the inverted check copy)
      trans.pid  = usb_transaction::usb_pid_e'(pid_byte[3:0]);
      trans.kind = usb_transaction::USB_ITEM_NORMAL;

      case (trans.pid)
        usb_transaction::PID_OUT,
        usb_transaction::PID_IN,
        usb_transaction::PID_SETUP,
        usb_transaction::PID_SOF: begin
          // Token or SOF: exactly 16 bits after the PID (11 field bits + 5 CRC5 bits)
          for (int i = 0; i < 16; i++) begin
            get_next_bit(raw_bit, eop);
            if (eop) break;
            token_payload[i] = raw_bit;
          end
          if (bitstuff_error && cfg.allow_bitstuff_err && !trans.from_device) begin
            `uvm_info(`gfn, "Expected bitstuffing error from host in token/SOF packet", UVM_LOW)
            valid = 1'b0;
          end else begin
            if (trans.pid == usb_transaction::PID_SOF) begin
              trans.frame_num = token_payload[10:0];
            end else begin
              trans.addr = token_payload[6:0];
              trans.endp = token_payload[10:7];
            end
            trans.crc5 = {<<{token_payload[15:11]}};
          end
        end

        usb_transaction::PID_DATA0,
        usb_transaction::PID_DATA1: begin
          // DATA packet: read bytes (LSB first) until the EOP
          bit_cnt = 0;
          forever begin
            get_next_bit(raw_bit, eop);
            if (eop) break;
            cur_byte[bit_cnt] = raw_bit;
            bit_cnt++;
            if (bit_cnt == 8) begin
              bytes.push_back(cur_byte);
              bit_cnt = 0;
            end
          end
          if (bitstuff_error && cfg.allow_bitstuff_err && !trans.from_device) begin
            `uvm_info(`gfn, "Expected bitstuffing error from host in DATA packet", UVM_LOW)
            valid = 1'b0;
          end else if (bit_cnt != 0) begin
            `uvm_error(`gfn, $sformatf("DATA ended with %0d leftover bits (not a full byte)", bit_cnt))
            valid = 1'b0;
          end else if (bytes.size() < 2) begin
            `uvm_error(`gfn, $sformatf("DATA without CRC16: only %0d bytes", bytes.size()))
            valid = 1'b0;
          end else begin
            // The last 2 bytes are the CRC16: keep them out of the payload
            trans.data = new[bytes.size() - 2];
            foreach (trans.data[i]) trans.data[i] = bytes[i];
            trans.crc16 = {<<{bytes[bytes.size() - 2], bytes[bytes.size() - 1]}};

            // Validate CRC16 of DATA packets transmitted by the DUT.
            if (cfg.check_dut_crc16 && trans.from_device) begin
              bit [15:0] expected_crc16;
              bit [15:0] received_crc16;

              expected_crc16 = calc_expected_crc16(trans.data);
              received_crc16 = {bytes[bytes.size() - 1],
                                bytes[bytes.size() - 2]};

              if (received_crc16 !== expected_crc16) begin
                `uvm_error(`gfn,
                  $sformatf("DUT CRC16 mismatch: expected 0x%04h, received 0x%04h",
                            expected_crc16, received_crc16))
                valid = 1'b0;
              end else begin
                `uvm_info(`gfn,
                  $sformatf("DUT CRC16 validated: 0x%04h (%0d payload bytes)",
                            received_crc16, trans.data.size()),
                  UVM_LOW)
              end
            end
          end

          // Validate bit stuffing of DATA packets transmitted by the DUT.
          if (check_packet_bitstuff) begin
            if (bitstuff_error) begin
              `uvm_error(`gfn,
                "DUT DATA packet contains a bit stuffing violation")
              valid = 1'b0;
            end else if (valid) begin
              `uvm_info(`gfn,
                $sformatf("DUT bit stuffing validated: %0d stuffed bits",
                          stuffed_bits_cnt),
                UVM_LOW)
            end
          end
        end


        usb_transaction::PID_ACK,
        usb_transaction::PID_NAK,
        usb_transaction::PID_STALL,
        usb_transaction::PID_NYET: begin
          // Handshake: the packet ends after the PID, nothing else to read
        end

        default: begin
          `uvm_error(`gfn, $sformatf("PID not supported by the monitor: 0x%0h", pid_byte[3:0]))
          valid = 1'b0;
        end
      endcase
    end

    // 4. Wait for the End of Packet (SE0), even for an invalid packet, so we
    //    do not resync in the middle of garbage
    while (!line_is_se0()) begin
      @(posedge vif.clk_i);
    end

    // Wait for the line to return to idle (J) after the EOP
    while (line_is_se0()) begin
      @(posedge vif.clk_i);
    end
  endtask
endclass
