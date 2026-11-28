class usbdev_aon_wake_disconnect_vseq extends usbdev_base_vseq;

  `uvm_object_utils(usbdev_aon_wake_disconnect_vseq)

  virtual usb20_if vif;
  usb_transaction  req;

  function new(string name = "usbdev_aon_wake_disconnect_vseq");
    super.new(name);
  endfunction


  // Turn off monitor because we drive raw electrical signaling (D+/D-/VBUS)
  // rather than framed USB packets
  virtual task pre_start();
    super.pre_start();
    if (cfg != null && cfg.m_usb20_agent_cfg != null) begin
      cfg.m_usb20_agent_cfg.en_monitor = 1'b0;
    end
  endtask

  // Re-enable monitor and restore VBUS after body(), in case multiple vseqs are chained
  virtual task post_start();
    if (vif != null) begin
      vif.drive_vbus = 1'b1;
    end
    if (cfg != null && cfg.m_usb20_agent_cfg != null) begin
      cfg.m_usb20_agent_cfg.en_monitor = 1'b1;
    end
    super.post_start();
  endtask

  virtual task dut_init(string reset_kind = "HARD");
    super.dut_init(reset_kind);

    if (cfg != null && cfg.m_usb20_agent_cfg != null) begin
      cfg.m_usb20_agent_cfg.en_monitor = 1'b0;
    end
    if (!uvm_config_db#(virtual usb20_if)::get(null, "*", "vif", vif)) begin
      `uvm_fatal(get_type_name(), "Failed to get 'vif' (usb20_if) from uvm_config_db")
    end

    // Ensure VBUS/SENSE starts asserted
    vif.drive_vbus = 1'b1;
  endtask

  virtual task body();

    // Step 1: Connect the USB Device to the USB host model
    // Wait until usbctrl.enable (set in super.dut_init) asserts the D+ pullup
    while (vif.usb_dp_pullup_en_o !== 1'b1) begin
      cfg.clk_rst_vif.wait_clks(1);
    end

    // Send a Bus Reset so the device enters LinkActiveNoSOF
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h,
                    {kind == usb_transaction::USB_ITEM_BUS_RESET;})
    csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkActiveNoSOF));

    // Step 2: Enable the AON/Wake module, leaving it to maintain the pullup state
    // Ensure the bus is in Idle (J: D+ = 1, D- = 0) and VBUS is present before handing over to AON
    vif.cio_usb_dp_i = 1'b1;
    vif.cio_usb_dn_i = 1'b0;
    vif.cio_sense_i  = 1'b1;

    // Wait ~40 us (8 AON clock cycles at 200 kHz) in Idle (J) so the AON filters
    // clear the initial Bus Reset before enabling the AON/Wake module
    cfg.clk_rst_vif.wait_clks(40 * 48);

    csr_wr(.ptr(ral.wake_control.suspend_req), .value(1'b1));
    csr_spinwait(.ptr(ral.wake_events.module_active), .exp_data(1'b1));

    // Step 3: Verify that the D+ pullup remains asserted and wake_req_aon_o is not asserted yet
    `DV_CHECK_EQ(vif.usb_dp_pullup_en_o, 1'b1,
                 "D+ pullup should remain enabled while AON/Wake module is active")
    `DV_CHECK_EQ(vif.wake_req_aon_o, 1'b0, "wake_req_aon_o should be 0 before VBUS disconnection")

    // Step 4: Lower the VBUS/SENSE signal 
    // (keep D+ = 1, D- = 0 so bus_not_idle / bus_reset do not trigger while AON is monitoring)
    vif.cio_sense_i = 1'b0;

    // Wait ~60 us (12 AON clock cycles at 200kHz = 60 * 48 USB clocks) so filter_sense
    // (2 sync + 3 filter AON clks) latches sense_lost and CDC (clock domain crossing)
    // propagates it to wake_events
    cfg.clk_rst_vif.wait_clks(60 * 48);

    // Step 5: Check that 'wake_req_aon_o' from 'usbdev_aon_wake' becomes asserted
    `DV_CHECK_EQ(vif.wake_req_aon_o, 1'b1,
                 "wake_req_aon_o should be asserted after VBUS/SENSE loss")

    // Step 6: Read 'wake_events' CSR and check that only 'disconnected' ( 'module_active')
    // are asserted
    csr_rd_check(.ptr(ral.wake_events.module_active), .compare_value(1'b1));
    csr_rd_check(.ptr(ral.wake_events.disconnected), .compare_value(1'b1));
    csr_rd_check(.ptr(ral.wake_events.bus_reset), .compare_value(1'b0));
    csr_rd_check(.ptr(ral.wake_events.bus_not_idle), .compare_value(1'b0));
    // Step 7: Disable the AON/Wake module and verify that the D+ pullup is dropped
    // and the USB device remains disconnected
    csr_wr(.ptr(ral.wake_control.wake_ack), .value(1'b1));

    // Wait for the AON/Wake module to deactivate and clear latched events across the CDC
    csr_spinwait(.ptr(ral.wake_events.module_active), .exp_data(1'b0));
    csr_spinwait(.ptr(ral.wake_events.disconnected), .exp_data(1'b0));

    // Verify wake request and disconnected events are cleared
    `DV_CHECK_EQ(vif.wake_req_aon_o, 1'b0, "wake_req_aon_o should be cleared after wake ack")

    csr_rd_check(.ptr(ral.wake_events.disconnected), .compare_value(1'b0));

    // Verify the D+ pullup is now deasserted (usb_pullup_en_o = connect_en_i & usb_sense_i)
    // and the device reports LinkDisconnected with VBUS/SENSE low
    `DV_CHECK_EQ(vif.usb_dp_pullup_en_o, 1'b0,
                 "D+ pullup should be deasserted after disabling AON/Wake with VBUS low")
    csr_rd_check(.ptr(ral.usbstat.link_state), .compare_value(LinkDisconnected));
    csr_rd_check(.ptr(ral.phy_pins_sense.pwr_sense), .compare_value(1'b0));

  endtask
endclass : usbdev_aon_wake_disconnect_vseq
