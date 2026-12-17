class usbdev_setup_priority_vseq extends  usbdev_rx_full_vseq;
    `uvm_object_utils(usbdev_setup_priority_vseq)

    function new(string name= "usbdev_setup_priority_vseq");
        super.new(name);
    endfunction

    virtual task body();
        bit [4:0]      out_bufs[$];  // OUT buffers handed to the DUT, in the order they leave the FIFO
        uvm_reg_data_t depth;        // receives rx_depth
        uvm_reg_data_t rxfifo_val;   // receives each rxfifo read
        bit [3:0]      exp_ep;       // expected fields of the rxfifo entry being checked
        bit            exp_setup;
        bit [4:0]      exp_buf;

        // SETUP on endpoint 0, OUT on endpoint 1
        ep = 0;
        configure_and_connect();  // also hands 1 SETUP buffer and 1 OUT buffer to the DUT
        csr_wr(.ptr(ral.ep_out_enable[0]), .value(2'b11));
        csr_wr(.ptr(ral.rxenable_out),     .value(2'b11));

        // 8 buffers in the Available OUT FIFO (out_buf was the first)
        out_bufs.push_back(out_buf);
        for (int i = 0; i < 7; i++) begin
            bit [4:0] b;
            do begin
                b = $urandom_range(0, 31);
            end while (b inside {setup_buf, in_buf, out_bufs});  // must be a buffer not used yet
            csr_wr(.ptr(ral.avoutbuffer), .value(b));
            out_bufs.push_back(b);
        end

        // 7 OUT packets to endpoint 1, all ACKed, rxfifo not read
        ep = 1;
        for (int i = 0; i < 7; i++) begin
            send_no_pop(1'b0, i);
        end
        csr_rd(.ptr(ral.usbstat.rx_depth), .value(depth));
        `DV_CHECK_EQ(depth, 7, "rx_depth after 7 OUTs")

        // The 8th OUT is NAKed: the last slot is reserved for SETUP
        send_no_pop(1'b0, 7, usb_transaction::PID_NAK);  // index 7 = DATA1, the expected toggle
        csr_rd(.ptr(ral.usbstat.rx_depth), .value(depth));
        `DV_CHECK_EQ(depth, 7, "rx_depth after the NAKed OUT")

        // The SETUP to endpoint 0 is ACKed and takes the last slot
        ep = 0;
        send_no_pop(1'b1, 0);
        csr_rd(.ptr(ral.usbstat.rx_depth), .value(depth));
        `DV_CHECK_EQ(depth, 8, "rx_depth after the SETUP")

        // read the 8 entries and check ep, setup and buffer of each one
        for (int i = 0; i < 8; i++) begin
            csr_rd(.ptr(ral.rxfifo), .value(rxfifo_val));  // pops one entry
            if (i < 7) begin  // entries 0..6: the OUT packets, in the order sent
                exp_ep = 1;  exp_setup = 0;  exp_buf = out_bufs[i];
            end else begin    // entry 7: the SETUP packet
                exp_ep = 0;  exp_setup = 1;  exp_buf = setup_buf;
            end
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), exp_ep, $sformatf("ep, entry %0d", i))
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.setup, rxfifo_val), exp_setup, $sformatf("setup, entry %0d", i))
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), exp_buf, $sformatf("buffer, entry %0d", i))
        end
        csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1));  // all entries were read
    endtask
endclass
