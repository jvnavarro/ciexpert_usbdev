
 // USBDEV host lost interrupt verification sequence.
 //
 // Test objective:
 // Verify that the host lost interrupt is asserted when no SOF
 // packet is received for approximately 4.096 ms, while USB
 // traffic keeps the bus from becoming idle.
 //
 // Verification scenario:
 // - Disable OUT endpoints.
 // - Select a random endpoint.
 // - Send an initial SOF packet.
 // - Clear and enable the host lost interrupt.
 // - Continuously transmit OUT and random DATA0 packets.
 // - Verify that the DUT does not respond.
 // - Wait for the host lost interrupt.
 // - Check the physical interrupt pin and USB status.
 // - Disable and clear interrupts.

class usbdev_host_lost_vseq extends usbdev_base_vseq;

  `uvm_object_utils(usbdev_host_lost_vseq)

  function new(string name = "usbdev_host_lost_vseq");
    super.new(name);
  endfunction

  // Generate an OUT transaction with randomized DATA0 payload.
  virtual task send_out_traffic(bit [3:0] ep_val);

    usb_transaction token_req;
    usb_transaction idle_req;
    usb_transaction data_req;
    usb_transaction usb_rsp;
    uvm_sequence_item rsp_base;
    int unsigned extra_idle_bits;

    // Send OUT token.
    `uvm_do_on_with(token_req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_OUT;
      addr == 7'h12;
      endp == ep_val;
      dir_in == 1'b0;
      data.size() == 0;
    })

    // The driver already inserts two bit times before each packet.
    // Add zero to four extra bit times.
    extra_idle_bits = $urandom_range(4, 0);

    if (extra_idle_bits != 0) begin
      `uvm_do_on_with(idle_req, p_sequencer.usb20_sequencer_h, {
        kind == usb_transaction::USB_ITEM_IDLE;
        idle_bits == extra_idle_bits;
      })
    end

    // Send DATA0 with randomized payload and length.
    data_req = usb_transaction::type_id::create("data_req");

    start_item(data_req, -1, p_sequencer.usb20_sequencer_h);

    if (!data_req.randomize() with {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_DATA0;
      dir_in == 1'b0;
    }) begin
      `uvm_fatal(get_type_name(), "DATA0 randomization failed")
    end

    data_req.want_rsp = 1'b1;

    finish_item(data_req);

    // Verify that the DUT did not respond.
    get_response(rsp_base);

    if (!$cast(usb_rsp, rsp_base)) begin
      `uvm_fatal(get_type_name(), "Invalid USB response type")
    end

    `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                 "Unexpected response from DUT")

  endtask


  virtual task body();

    usb_transaction sof_req;
    usb_transaction reset_req;
    uvm_reg_data_t host_lost;
    uvm_reg_data_t intr_state_val;
    uvm_reg_data_t device_addr;

    bit [3:0] ep_default;
    bit stop_traffic;
    bit interrupt_seen;

    int unsigned elapsed_clks;
    int unsigned packet_count;

    localparam int unsigned TIMEOUT_CLKS = 4100 * 48;
    localparam int unsigned POLL_CLKS = 128;

    stop_traffic = 1'b0;
    interrupt_seen = 1'b0;
    elapsed_clks = 0;
    packet_count = 0;

    `uvm_info(get_type_name(),
              "Starting host lost interrupt test", UVM_LOW)

    // Disable all OUT endpoints, including endpoint 0,
    // which is enabled by the lightweight base sequence.
    csr_wr(.ptr(ral.ep_out_enable[0]), .value(12'h000));

    // Select a random endpoint.
    ep_default = $urandom_range(11, 0);

    `uvm_info(get_type_name(),
              $sformatf("Selected OUT endpoint: %0d", ep_default),
              UVM_LOW)
    // Perform USB bus reset to activate the link.
`uvm_info(get_type_name(), "Sending USB Bus Reset", UVM_LOW)

csr_spinwait(.ptr(ral.usbstat.link_state),
             .exp_data(LinkPowered));

`uvm_do_on_with(reset_req, p_sequencer.usb20_sequencer_h, {
  kind == usb_transaction::USB_ITEM_BUS_RESET;
  reset_us inside {[10:20]};
})

csr_spinwait(.ptr(ral.usbstat.link_state),
             .exp_data(LinkActiveNoSOF));

`uvm_info(get_type_name(), "Link entered LinkActiveNoSOF", UVM_LOW)

csr_wr(.ptr(ral.usbctrl.device_address), .value(7'h12));

csr_rd(.ptr(ral.usbctrl.device_address), .value(device_addr));

`DV_CHECK_EQ(device_addr, 7'h12,
             "Device address not restored after Bus Reset")

    // Send the initial SOF packet.
    `uvm_do_on_with(sof_req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_SOF;
      frame_num == 11'd1;
      data.size() == 0;
      dir_in == 1'b0;
    })

    `uvm_info(get_type_name(),
              "Initial SOF packet transmitted", UVM_LOW)
csr_spinwait(.ptr(ral.usbstat.link_state),
             .exp_data(LinkActive));

`uvm_info(get_type_name(), "Link entered LinkActive", UVM_LOW)

    // Clear any pending host lost interrupt.
    csr_wr(.ptr(ral.intr_state),
           .value(32'h1 << IntrHostLost));

    // Verify that host lost is initially deasserted.
    csr_rd(.ptr(ral.usbstat.host_lost), .value(host_lost));

    `DV_CHECK_EQ(host_lost, 1'b0,
                 "Host lost status already asserted")

    // Enable the host lost interrupt.
    csr_wr(.ptr(ral.intr_enable),
           .value(32'h1 << IntrHostLost));

    // Generate USB traffic while monitoring the interrupt.
    fork

      begin : traffic_generation

        while (!stop_traffic) begin
          send_out_traffic(ep_default);
          packet_count++;
        end

      end

      begin : interrupt_monitor

        while (elapsed_clks < TIMEOUT_CLKS) begin

          cfg.clk_rst_vif.wait_clks(POLL_CLKS);
          elapsed_clks += POLL_CLKS;

          csr_rd(.ptr(ral.intr_state),
                 .value(intr_state_val));

          if (intr_state_val[IntrHostLost]) begin
            interrupt_seen = 1'b1;
            break;
          end

        end

        stop_traffic = 1'b1;

      end

    join

    // Verify that the interrupt was detected.
    `DV_CHECK_EQ(interrupt_seen, 1'b1,
                 "Host lost interrupt timeout")

    // Verify the physical interrupt pin.
    `DV_CHECK_EQ(cfg.intr_vif.pins[IntrHostLost], 1'b1,
                 "Host lost interrupt pin not asserted")

    // Verify the USB status register.
    csr_rd(.ptr(ral.usbstat.host_lost), .value(host_lost));

    `DV_CHECK_EQ(host_lost, 1'b1,
                 "Host lost status bit not asserted")

    `uvm_info(get_type_name(),
              $sformatf("Completed OUT transactions: %0d",
                        packet_count), UVM_LOW)

    `uvm_info(get_type_name(),
              $sformatf("Polling clock cycles: %0d",
                        elapsed_clks), UVM_LOW)

    // Disable and clear interrupts.
    csr_wr(.ptr(ral.intr_enable), .value(0));

    clear_all_interrupts();

    `uvm_info(get_type_name(),
              "Host lost interrupt test completed", UVM_LOW)

  endtask

endclass : usbdev_host_lost_vseq

