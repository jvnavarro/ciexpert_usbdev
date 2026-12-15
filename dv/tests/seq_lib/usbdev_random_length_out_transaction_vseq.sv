
class usbdev_random_length_out_transaction_vseq extends usbdev_base_vseq;

  `uvm_object_utils(usbdev_random_length_out_transaction_vseq)

  rand bit [3:0] ep_default;

  constraint ep_default_c {
    ep_default inside {[0:11]};
  }

  bit randomize_length = 1'b1;
  bit [6:0] num_of_bytes = 0;
  bit [4:0] out_buffer_id = 5'd7;

  usb_transaction req;

  function new(string name = "usbdev_random_length_out_transaction_vseq");
    super.new(name);
  endfunction

  virtual task body();

    `DV_CHECK_RANDOMIZE_FATAL(this)

    initialize_out_transaction();
    configure_out_trans();
    send_out_packet();
    check_pkt_received();

    `uvm_info(get_type_name(),
              "OUT transaction verification completed successfully",
              UVM_LOW)

  endtask

  // Initialize the USB link and restore the device address.
  virtual task initialize_out_transaction();

    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_BUS_RESET;
    })

    csr_spinwait(.ptr(ral.usbstat.link_state),
                 .exp_data(LinkActiveNoSOF));

    csr_wr(.ptr(ral.usbctrl),
           .value((uvm_reg_data_t'(7'h12) <<
                   ral.usbctrl.device_address.get_lsb_pos()) |
                  (uvm_reg_data_t'(1'b1) <<
                   ral.usbctrl.enable.get_lsb_pos())),
           .predict(1'b1));

  endtask

  // Enable the selected OUT endpoint and provide a receive buffer.
  virtual task configure_out_trans();

    uvm_reg_data_t out_mask;
    uvm_reg_data_t preserve;
    uvm_reg_data_t reg_value;

    out_mask = 32'h1 << ep_default;
    preserve = 32'h00000fff & ~out_mask;

    csr_rd(.ptr(ral.ep_out_enable[0]), .value(reg_value));

    csr_wr(.ptr(ral.ep_out_enable[0]),
           .value(reg_value | out_mask));

    csr_wr(.ptr(ral.rxenable_out),
           .value((preserve << 16) | out_mask));

    csr_wr(.ptr(ral.avoutbuffer),
           .value(out_buffer_id));

    `uvm_info(get_type_name(),
              $sformatf("Configured OUT endpoint %0d, buffer %0d",
                        ep_default, out_buffer_id),
              UVM_LOW)

  endtask

  // Send an OUT token followed by a DATA0 packet.
  virtual task send_out_packet();

    uvm_sequence_item rsp_base;
    usb_transaction usb_rsp;

    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid  == usb_transaction::PID_OUT;
      addr == 7'h12;
      endp == ep_default;
      dir_in == 1'b0;
    })

    req = usb_transaction::type_id::create("req");

    start_item(req, -1, p_sequencer.usb20_sequencer_h);

    `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid  == usb_transaction::PID_DATA0;
      dir_in == 1'b0;
      !randomize_length -> data.size() == num_of_bytes;
    )

    req.want_rsp = 1'b1;

    `uvm_info(get_type_name(),
              $sformatf("Sending DATA0 packet with %0d payload bytes",
                        req.data.size()),
              UVM_LOW)

    finish_item(req);

    get_response(rsp_base);

    `DV_CHECK_FATAL($cast(usb_rsp, rsp_base),
                    "Failed to cast USB response")

    `DV_CHECK_EQ(usb_rsp.no_response, 1'b0,
                 "DUT did not respond to DATA0")

    `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                 "Expected ACK handshake")

    `uvm_info(get_type_name(),
              "ACK handshake verified",
              UVM_LOW)

  endtask

  // Verify packet reception, RX FIFO metadata and SRAM contents.
  virtual task check_pkt_received();

    uvm_reg_data_t rxfifo_val;
    bit [31:0] word;

    // The RX FIFO must contain the received packet.
    csr_rd_check(.ptr(ral.intr_state.pkt_received),
                 .compare_value(1'b1));

    // Reading RX FIFO removes the received packet descriptor.
    csr_rd(.ptr(ral.rxfifo), .value(rxfifo_val));

    `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val),
                 out_buffer_id, "rxfifo.buffer")

    `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val),
                 ep_default, "rxfifo.ep")

    `DV_CHECK_EQ(get_field_val(ral.rxfifo.setup, rxfifo_val),
                 1'b0, "rxfifo.setup")

    `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val),
                 req.data.size(), "rxfifo.size")

    `uvm_info(get_type_name(),
              "RX FIFO metadata verified",
              UVM_LOW)

    // Compare all received payload bytes against transmitted data.
    for (int i = 0; i < (req.data.size() + 3) / 4; i++) begin

      mem_rd(.ptr(ral.buffer),
             .offset(out_buffer_id * 16 + i),
             .data(word));

      for (int b = 0; b < 4; b++) begin

        if (i * 4 + b < req.data.size()) begin

          `DV_CHECK_EQ(word[b*8 +: 8],
                       req.data[i*4 + b],
                       $sformatf("SRAM mismatch at byte %0d",
                                 i*4 + b))

        end

      end

    end

    `uvm_info(get_type_name(),
              $sformatf("Verified %0d payload bytes in SRAM",
                        req.data.size()),
              UVM_LOW)

    // Emptying RX FIFO must clear the status interrupt.
    csr_rd_check(.ptr(ral.intr_state.pkt_received),
                 .compare_value(1'b0));

  endtask

endclass : usbdev_random_length_out_transaction_vseq

