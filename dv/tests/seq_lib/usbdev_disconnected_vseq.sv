// USBDEV disconnection interrupt verification sequence.
//
// Test objective:
// Verify that removing VBUS causes the USB link to enter the disconnected
// state and asserts the disconnected interrupt.
//
// Verification scenario:
// - Enable and clear the disconnected interrupt.
// - Wait for the USB link to leave the disconnected state.
// - Configure a random OUT endpoint and provide an available buffer.
// - Send a SOF packet and monitor the USB reference signal.
// - Verify that the disconnected interrupt register and pin are low.
// - Remove VBUS through the USB interface.
// - Verify physical interrupt assertion.
// - Verify the disconnected link state and interrupt register.
// - Restore VBUS.

class usbdev_disconnected_vseq extends usbdev_base_vseq;
  `uvm_object_utils(usbdev_disconnected_vseq)

  virtual usb20_if vif;

  function new(string name = "usbdev_disconnected_vseq");
    super.new(name);
  endfunction

  virtual task body();
    uvm_reg_data_t link_state;
    uvm_reg_data_t ep_enable;
    uvm_reg_data_t out_mask;
    uvm_reg_data_t preserve_mask;
    bit [3:0] ep_default;
    usb_transaction sof_req;
    bit ref_val_seen;

    if (!uvm_config_db#(virtual usb20_if)::get(null, "*", "vif", vif)) begin
      `uvm_fatal(get_type_name(), "Failed to get USB interface")
    end

    `uvm_info(get_type_name(), "Starting disconnected interrupt test", UVM_LOW)

    // Ensure that VBUS is present before testing disconnection.
    vif.drive_vbus = 1'b1;

    // Enable the disconnected interrupt and clear any pending event.
    csr_wr(.ptr(ral.intr_enable.disconnected), .value(1'b1));
    csr_wr(.ptr(ral.intr_state.disconnected), .value(1'b1));

    // The link must first leave LinkDisconnected.
    for (int i = 0; i < 100; i++) begin
      csr_rd(.ptr(ral.usbstat.link_state), .value(link_state));
      if (link_state != LinkDisconnected) break;
      cfg.clk_rst_vif.wait_clks(10);
    end

    `DV_CHECK_NE(link_state, LinkDisconnected,
                 "USB link did not leave the disconnected state")

    // Select a random OUT endpoint.
    ep_default = $urandom_range(11, 0);

    out_mask = uvm_reg_data_t'(1) << ep_default;
    preserve_mask = 32'h00000FFF & ~out_mask;

    // Enable the selected OUT endpoint, preserving existing endpoints.
    csr_rd(.ptr(ral.ep_out_enable[0]), .value(ep_enable));
    csr_wr(.ptr(ral.ep_out_enable[0]), .value(ep_enable | out_mask));

    // Enable OUT reception for the selected endpoint.
    csr_wr(.ptr(ral.rxenable_out),
           .value((preserve_mask << 16) | out_mask));

    // Provide an available OUT buffer.
    csr_wr(.ptr(ral.avoutbuffer.buffer), .value(5'd7));

    `uvm_info(get_type_name(),
              $sformatf("Configured OUT endpoint %0d with buffer 7",
                        ep_default),
              UVM_LOW)

// Monitor the USB reference signal during SOF transmission.
ref_val_seen = 1'b0;

fork : sof_monitor

    begin
        wait (vif.usb_ref_val_o === 1'b1);
        ref_val_seen = 1'b1;

        `uvm_info(get_type_name(),
                  "USB reference signal detected",
                  UVM_LOW)
    end

    begin
        `uvm_do_on_with(sof_req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid == usb_transaction::PID_SOF;
            frame_num == 11'd1;
            data.size() == 0;
            dir_in == 1'b0;
        })

        `uvm_info(get_type_name(),
                  "SOF packet transmitted with frame number 1",
                  UVM_LOW)

        repeat (4) @(posedge vif.clk_i);

        disable sof_monitor;
    end

join

`DV_CHECK_EQ(ref_val_seen, 1'b1,
             "USB reference signal not detected during or after SOF")

     // Verify that the disconnected interrupt is initially deasserted.
     csr_rd_check(.ptr(ral.intr_state.disconnected), .compare_value(1'b0));     

     // Verify that the physical disconnected interrupt pin is low.
    `DV_CHECK_EQ(cfg.intr_vif.pins[IntrDisconnected], 1'b0,
             "Disconnected interrupt pin is high before VBUS removal")

    // Simulate physical disconnection by removing VBUS.
vif.drive_vbus = 1'b0;

// Wait for the physical disconnected interrupt pin to assert.
for (int i = 0; i < 40; i++) begin
    @(posedge vif.clk_i);
    if (cfg.intr_vif.pins[IntrDisconnected]) break;
end

`DV_CHECK_EQ(cfg.intr_vif.pins[IntrDisconnected], 1'b1,
             "Disconnected interrupt pin did not assert")

`uvm_info(get_type_name(),
          "Physical disconnected interrupt pin asserted",
          UVM_LOW)

// Verify the disconnected link state and interrupt register.
csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkDisconnected));
csr_spinwait(.ptr(ral.intr_state.disconnected), .exp_data(1'b1));

    `uvm_info(get_type_name(),
              "PASS: USB disconnection detected and interrupt asserted",
              UVM_LOW)

    // Restore VBUS for subsequent tests.
    vif.drive_vbus = 1'b1;
  endtask

endclass : usbdev_disconnected_vseq
