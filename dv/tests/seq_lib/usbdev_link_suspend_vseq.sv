// Adapted from the OpenTitan USBDEV link suspend sequence.
// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0.
// SPDX-License-Identifier: Apache-2.0

// Verify suspend detection in Powered and Active states,
// including optional VBUS disconnection and Bus Reset.

class usbdev_link_suspend_vseq extends usbdev_pkt_sent_vseq;

  `uvm_object_utils(usbdev_link_suspend_vseq)

  virtual usb20_if vif;

  rand bit gen_traffic;
  rand bit gen_disconnect_not_suspended;
  rand bit gen_reset_not_suspended;
  rand bit gen_reset_suspended;

  rand uint link_bus_reset_usecs;
  rand uint link_rst_suspend_clks;

  constraint link_bus_reset_usecs_c {
    link_bus_reset_usecs > 4;
    link_bus_reset_usecs < 10;
  }

  constraint link_rst_suspend_clks_c {
    link_rst_suspend_clks >= 3_100 * 48;
    link_rst_suspend_clks <= 6_200 * 48;
  }

  uint inter_sof_delay_clks = 1_000 * 48 - (32 * 4);

  function new(string name = "usbdev_link_suspend_vseq");
    super.new(name);
  endfunction

  // Wait for the expected USB link state.
  virtual task wait_for_link_state(
    uvm_reg_data_t expected_state,
    int unsigned timeout_clks
  );

    uvm_reg_data_t link_state;

    cfg.clk_rst_vif.wait_clks(timeout_clks);

    csr_rd(.ptr(ral.usbstat.link_state),
           .value(link_state));

    if (link_state != expected_state) begin
      `uvm_fatal(get_type_name(),
        $sformatf("Expected link state %0d, received %0d",
                  expected_state, link_state))
    end

    `uvm_info(get_type_name(),
      $sformatf("Expected link state reached: %0d",
                expected_state), UVM_LOW)

  endtask

  // Control the USB pull-up through USBCTRL.
  virtual task set_usb_connection(bit enabled);

    uvm_reg_data_t usbctrl_val;

    csr_rd(.ptr(ral.usbctrl), .value(usbctrl_val));

    usbctrl_val[ral.usbctrl.enable.get_lsb_pos()] = enabled;

    csr_wr(.ptr(ral.usbctrl),
           .value(usbctrl_val),
           .predict(1'b1));

    if (enabled)
      cfg.clk_rst_vif.wait_clks(16);

  endtask

  // Generate a USB Bus Reset.
  virtual task send_bus_reset(int unsigned duration_us);

    usb_transaction reset_req;

    `uvm_info(get_type_name(),
      $sformatf("Sending Bus Reset: %0d us", duration_us),
      UVM_LOW)

    `uvm_do_on_with(reset_req,
                    p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_BUS_RESET;
      reset_us == duration_us;
    })

  endtask

  // Generate a Start Of Frame packet.
  virtual task send_sof_packet(bit [10:0] frame);

    usb_transaction sof_req;

    `uvm_do_on_with(sof_req,
                    p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_SOF;
      frame_num == frame;
      data.size() == 0;
      dir_in == 1'b0;
    })

  endtask

  // Disconnect and reconnect VBUS.
  virtual task disconnect_and_reconnect();

    `uvm_info(get_type_name(),
              "Disconnecting VBUS", UVM_LOW)

    vif.drive_vbus = 1'b0;

    wait_for_link_state(LinkDisconnected, 12);

    vif.drive_vbus = 1'b1;

    cfg.clk_rst_vif.wait_clks(2 * 48);

    `uvm_info(get_type_name(),
              "VBUS reconnected", UVM_LOW)

  endtask

  // Configure the link and exercise suspend detection.
  virtual task run_and_suspend();

    uvm_reg_data_t intr_state_val;

    if (!uvm_config_db#(virtual usb20_if)::get(
          null, "*", "vif", vif)) begin
      `uvm_fatal(get_type_name(),
                 "Failed to obtain USB interface")
    end

    vif.drive_vbus = 1'b1;

    `uvm_info(get_type_name(),
      $sformatf(
        "Traffic=%0d DisconnectBefore=%0d ResetBefore=%0d ResetAfter=%0d",
        gen_traffic,
        gen_disconnect_not_suspended,
        gen_reset_not_suspended,
        gen_reset_suspended),
      UVM_LOW)

    `uvm_info(get_type_name(),
      $sformatf("Reset duration=%0d us Suspend wait=%0d cycles",
                link_bus_reset_usecs,
                link_rst_suspend_clks),
      UVM_LOW)

    if (gen_traffic) begin

      // Reuse the packet sent verification sequence.
      super.body();

      wait_for_link_state(LinkActiveNoSOF, 4);

      // Generate five SOF packets.
      for (int i = 0; i < 5; i++) begin
        send_sof_packet(11'(i + 1));
        cfg.clk_rst_vif.wait_clks(inter_sof_delay_clks);
      end

      wait_for_link_state(LinkActive, 4);

    end else begin

      // Return the device to the Powered state.
      set_usb_connection(1'b0);
      set_usb_connection(1'b1);

      wait_for_link_state(LinkPowered, 4);

    end

    // Clear any pending Link Suspend interrupt.
    csr_wr(.ptr(ral.intr_state),
           .value(32'h1 << IntrLinkSuspend));

    // Optional disconnection before suspend.
    if (gen_disconnect_not_suspended)
      disconnect_and_reconnect();

    // Optional Bus Reset before suspend.
    if (gen_disconnect_not_suspended ||
        gen_reset_not_suspended) begin

      send_bus_reset(link_bus_reset_usecs);

      wait_for_link_state(LinkActiveNoSOF, 12);

      gen_traffic = 1'b1;

    end

    // Keep the USB bus idle for more than 3 ms.
    `uvm_info(get_type_name(),
              "Waiting for USB suspend", UVM_LOW)

    cfg.clk_rst_vif.wait_clks(link_rst_suspend_clks);

    if (gen_traffic)
      wait_for_link_state(LinkSuspended, 4);
    else
      wait_for_link_state(LinkPoweredSuspended, 4);

    // Verify Link Suspend interrupt.
    cfg.clk_rst_vif.wait_clks(128);

    csr_rd(.ptr(ral.intr_state),
           .value(intr_state_val));

    `DV_CHECK_EQ(intr_state_val[IntrLinkSuspend],
                 1'b1,
                 "Link Suspend interrupt not asserted")

    `uvm_info(get_type_name(),
              "Link Suspend interrupt detected", UVM_LOW)

    // Clear and disable the interrupt.
    csr_wr(.ptr(ral.intr_state),
           .value(32'h1 << IntrLinkSuspend));

    csr_wr(.ptr(ral.intr_enable), .value(0));

  endtask

  virtual task body();

    // Randomize the suspend scenario explicitly.
    if (!this.randomize(
          gen_traffic,
          gen_disconnect_not_suspended,
          gen_reset_not_suspended,
          gen_reset_suspended,
          link_bus_reset_usecs,
          link_rst_suspend_clks)) begin

      `uvm_fatal(get_type_name(),
                 "Link Suspend randomization failed")

    end

    `uvm_info(get_type_name(),
              "Starting link suspend test", UVM_LOW)

    run_and_suspend();

    // Optional Bus Reset after suspend.
    if (gen_reset_suspended) begin

      send_bus_reset(link_bus_reset_usecs);

      wait_for_link_state(LinkActiveNoSOF, 12);

    end

    // Disconnect the device by removing its pull-up.
    set_usb_connection(1'b0);

    wait_for_link_state(LinkDisconnected, 4);

    // Remove VBUS.
    vif.drive_vbus = 1'b0;

    `uvm_info(get_type_name(),
              "Link suspend test completed", UVM_LOW)

  endtask

endclass : usbdev_link_suspend_vseq
